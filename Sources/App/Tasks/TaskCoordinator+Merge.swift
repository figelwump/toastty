import CoreState
import Foundation

/// How a Merge from the UI is carried out.
enum TaskMergeRoute: Equatable {
    /// The task's agent gets the merge message, from `merge_skill` and
    /// `merge_prompt`, checks the pull request with its merge skill, and
    /// calls `task.merge`.
    case agent
    /// Toastty merges at once: `merge = "direct"`. Failing checks refuse
    /// the merge.
    case direct
    /// "Merge Without Checks": Toastty merges at once, and failing checks
    /// that GitHub does not require do not refuse the merge. The user's
    /// click is the override; GitHub's merge state still decides.
    case withoutChecks
}

extension TaskCoordinator {
    /// The task space, pull request and checkout a merge acts on.
    struct MergeTarget {
        var taskSpaceID: UUID
        var pullRequest: WorkspacePullRequestLink
        var repoPath: String
    }

    // MARK: - Merge

    /// `task.merge`: what the merge skill calls once its checks pass. It
    /// records the user's acceptance and hands the merge to the merge
    /// coordinator, which merges at the checkout's commit, waits for
    /// GitHub's checks if they still run, and cleans up after the agent's
    /// turn ends for ordinary tasks. A release preparation merge leaves the
    /// space and worktree open. Returns at once. With `expectedHead`, the merge is
    /// refused unless the checkout is still at the commit the skill checked.
    /// Only an agent working on the task, or on its parent task, may call
    /// it; see `checkMergeCaller`.
    @discardableResult
    func merge(taskID: UUID, expectedHead: String?, caller: TaskCaller) throws -> TaskRecord {
        try beginMerge(taskID: taskID, expectedHead: expectedHead, caller: caller).record
    }

    /// `merge`, with the pull request script's first answer for this merge.
    private func beginMerge(
        taskID: UUID, expectedHead: String?, caller: TaskCaller
    ) throws -> (record: TaskRecord, answer: Task<WorkspaceMergeCoordinator.MergeAnswer, Never>) {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        try checkMergeCaller(record, caller: caller)
        if let expectedHead {
            guard (7...64).contains(expectedHead.count), expectedHead.allSatisfy(\.isHexDigit) else {
                throw TaskError("head must be a commit ID.")
            }
        }
        let target = try mergeTarget(record)
        try checkNotCancelled(record, caller: caller)
        return try startMerge(record, target: target, expectedHead: expectedHead)
    }

    /// How long `task.merge` from the socket waits for the merge's first
    /// answer. The pull request script usually answers in a few seconds;
    /// the CLI stops reading after 10.
    static let mergeAnswerWait: Duration = .seconds(8)

    /// `task.merge` from the socket: `merge`, then a wait for the pull
    /// request script's first answer for this merge, so that the caller
    /// learns of a refusal before it reports the merge. Throws the reason
    /// when Toastty refused the merge, the merge failed, or the task space
    /// or its pull request link changed meanwhile. Otherwise returns the
    /// task: merged, waiting for checks, or, after `wait`, still merging.
    func mergeAndAwaitAnswer(
        taskID: UUID,
        expectedHead: String?,
        caller: TaskCaller,
        wait: Duration = mergeAnswerWait
    ) async throws -> TaskRecord {
        let (started, answerTask) = try beginMerge(taskID: taskID, expectedHead: expectedHead, caller: caller)
        let answer = await Self.value(of: answerTask, within: wait)
        let record = records.record(id: taskID) ?? started
        switch answer {
        case nil, .merged?, .waitingForChecks?:
            return record
        case .stopped(let reason, .refused)?:
            throw TaskError("Toastty refused to merge \(record.title), and nothing changed: \(reason)")
        case .stopped(let reason, _)?:
            throw TaskError(
                "Toastty could not finish the merge of \(record.title): \(reason). "
                    + "Check the pull request on GitHub before you report or merge again."
            )
        case .replaced?:
            throw TaskError(
                "The merge of \(record.title) ended without an answer: its task space or pull request link changed "
                    + "while Toastty merged. Check the pull request on GitHub before you report or merge again."
            )
        }
    }

    /// The task's value, or `nil` when `limit` passes first. The task runs on.
    private static func value<Value: Sendable>(of task: Task<Value, Never>, within limit: Duration) async -> Value? {
        let answered = FirstAnswer()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
            let timer = Task { @MainActor in
                try? await Task.sleep(for: limit)
                guard answered.claim() else { return }
                continuation.resume(returning: nil)
            }
            Task { @MainActor in
                let value = await task.value
                guard answered.claim() else { return }
                timer.cancel()
                continuation.resume(returning: value)
            }
        }
    }

    /// `task.request-merge`: the user's acceptance given outside the task,
    /// for example through an outside coordinator. It is allowed where the
    /// Merge button is offered, and it always goes through the task's agent,
    /// so the agent's checks run even in a project with `merge = "direct"`.
    func requestMergeFromOutside(taskID: UUID) throws {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        guard let item = board?.items().first(where: { $0.taskID == taskID }) else {
            throw TaskError("Toastty has not read the state of \(record.title) yet. Try again.")
        }
        guard TaskBoardPresentation.detailActions(item).contains(.merge) else {
            let reason = item.pullRequest == nil
                ? "it has no pull request"
                : TaskBoardPresentation.statusLine(item)
            throw TaskError("Merge is not available for \(record.title) now: \(reason).")
        }
        try requestMerge(taskID: taskID, route: .agent)
    }

    /// Merge from the UI: the top bar's button and its shortcut, the
    /// sidebar's menu, and the Tasks view. With the agent route, the
    /// task's agent gets the merge prompt and decides; `nil` takes the
    /// route from tasks.toml.
    ///
    /// `onStart` runs once, when this merge starts: the task's agent has the
    /// merge prompt, or the pull request script took a direct merge. It can
    /// be long after the call, and it never runs for a merge that is
    /// refused, cancelled or not delivered, or whose agent does not start.
    ///
    /// Returns what the merge prompt waits for after the first try, `nil`
    /// once the agent has it, or for a merge that Toastty makes itself.
    @discardableResult
    func requestMerge(
        taskID: UUID, route requestedRoute: TaskMergeRoute? = nil, onStart: @escaping @MainActor () -> Void = {}
    ) throws -> TaskMergePromptWait? {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        let target = try mergeTarget(record)
        let config = try? configLoader()
        let workspaceConfig = record.projectRoot.flatMap { config?.workspace(forProjectRoot: $0, homeDirectoryPath: homeDirectoryPath) }
        let mode = workspaceConfig?.merge ?? config?.defaults.merge ?? .agent
        let route = requestedRoute ?? (mode == .direct ? .direct : .agent)
        if route != .agent {
            let answer = try startMerge(
                record, target: target, expectedHead: nil, allowsFailingChecks: route == .withoutChecks
            ).answer
            Task {
                switch await answer.value {
                case .merged, .waitingForChecks: onStart()
                case .stopped, .replaced: break
                }
            }
            return nil
        }
        let mergeSkill = workspaceConfig?.mergeSkill ?? config?.defaults.mergeSkill
        let mergePrompt = workspaceConfig?.mergePrompt ?? config?.defaults.mergePrompt
        let prompt = MergePrompt(
            text: TaskPrompt.merge(skill: mergeSkill, prompt: mergePrompt, pullRequestURL: target.pullRequest.url),
            withoutSkills: TaskPrompt.merge(
                skill: mergeSkill,
                prompt: mergePrompt,
                pullRequestURL: target.pullRequest.url,
                skills: Self.skillsMissing()
            )
        )
        let requestedAt = now()
        try saveMergeState(taskID: taskID) {
            // A new Merge takes the place of a merge prompt that still waits.
            $0.apply(.dropped)
            $0.apply(.requested(at: requestedAt, hold: nil, typedAt: nil))
        }
        mergeDeliveryTasks.removeValue(forKey: taskID)?.cancel()
        mergeDraftReleases[taskID] = nil
        let delivery = MergePromptDelivery(
            prompt: prompt, taskID: taskID, target: target, requestedAt: requestedAt, onStart: onStart
        )
        do {
            try startMergePromptDelivery(delivery)
        } catch {
            try? saveMergeState(taskID: taskID) { $0.apply(.dropped) }
            refreshMergePromptDraftNotices()
            throw error
        }
        let wait = records.record(id: taskID)?.mergePromptWait
        ToasttyLog.info("Asked a task's agent to merge", category: .tasks, metadata: [
            "task_id": taskID.uuidString,
            "pull_request": String(target.pullRequest.number),
            "waits_for": wait.map { $0.hold?.rawValue ?? "unknown" } ?? "none",
        ])
        return wait
    }

    /// The user asked for the merge, and no agent checks it yet: Toastty
    /// starts the task's agent, or waits for its prompt.
    func isMergeStarting(taskID: UUID) -> Bool {
        records.record(id: taskID)?.mergePromptWait != nil
    }

    /// The user's word that the agent's prompt is empty, for the merge
    /// prompt of the Merge at `requestedAt` that waits because a person
    /// typed there at `typedAt`. Toastty then
    /// types the merge prompt at the agent's next check, within a second.
    /// `false` when the merge no longer waits for that typing: the user
    /// typed again, or the wait ended.
    func sendMergePromptAnyway(taskID: UUID, requestedAt: Date, typedAt: Date?) -> Bool {
        guard let typedAt, let wait = records.record(id: taskID)?.mergePromptWait, wait.since == requestedAt,
              wait.hold == .possibleDraft, wait.typedAt == typedAt, mergeDeliveryTasks[taskID] != nil else { return false }
        mergeDraftReleases[taskID] = typedAt
        return true
    }

    /// Stops a merge the user accepted: the agent's check, or Toastty's
    /// wait for GitHub's checks. The wait ends here, and the done mark goes
    /// too; the pull request script also refuses a waiting merge without
    /// it. A `task.merge` from the turn that was checking is refused after
    /// this.
    func cancelMerge(taskID: UUID) throws {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        let taskSpaceID = record.taskSpaceWorkspaceID
        let request = taskSpaceID.flatMap { merges?.request(workspaceID: $0) }
        guard record.mergeRequestedAt != nil || request != nil else {
            throw TaskError("No merge of task \(record.title) is under way.")
        }
        if let taskSpaceID, merges?.isScriptRunning(workspaceID: taskSpaceID) == true {
            throw TaskError("Toastty is merging the pull request right now, so the merge cannot be cancelled.")
        }
        switch request?.phase {
        case .awaitingMerge?, .holdingCleanup?, .cleaningUp?:
            throw TaskError("The pull request has merged.")
        case .merging?, .closing?:
            throw TaskError("Toastty is merging the pull request right now, so the merge cannot be cancelled.")
        case .awaitingChecks?, .failed?, nil:
            break
        }
        let cancelledAt = now()
        try saveMergeState(taskID: taskID) {
            // A merge prompt that waits ends as cancelled; a merge that the
            // agent checks, or that waits for GitHub, is cancelled the same.
            if $0.apply(.cancelled(at: cancelledAt)) == false {
                $0.mergeRequestedAt = nil
                $0.mergeCancelledAt = cancelledAt
            }
        }
        mergeDeliveryTasks.removeValue(forKey: taskID)?.cancel()
        mergeDraftReleases[taskID] = nil
        refreshMergePromptDraftNotices()
        // Before the done mark clears, so the wait does not end as a merge
        // that stopped.
        if let taskSpaceID {
            merges?.cancelWaitingMerge(workspaceID: taskSpaceID)
        }
        if record.release == nil, let taskSpaceID, store.state.workspacesByID[taskSpaceID]?.doneAt != nil {
            _ = store.send(.setWorkspaceDone(workspaceID: taskSpaceID, doneAt: nil))
        }
        ToasttyLog.info("Cancelled a task's merge", category: .tasks, metadata: ["task_id": taskID.uuidString])
    }

    // MARK: - Done without a merge

    /// `task.ready-for-review`: the agent's work has no pull request and is
    /// ready for the user to look at.
    @discardableResult
    func readyForReview(taskID: UUID) throws -> TaskRecord {
        guard records.record(id: taskID) != nil else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        // The latest mark wins: work marked ready no longer waits for a
        // reply, or on anything outside Toastty.
        try saveMergeState(taskID: taskID) {
            $0.readyForReviewAt = self.now()
            $0.replyRequest = nil
            $0.waiting = nil
        }
        return records.record(id: taskID)!
    }

    /// `task.waiting`: the agent ends its turn to wait on something outside
    /// Toastty, such as an email reply or a date. The task rests in Idle
    /// with `reason`, and a parent does not finish through its children.
    /// At `wakeAt`, Toastty sends the agent one line to go on. A new mark
    /// replaces the old one, and, as the latest mark, ends a ready mark:
    /// the work is not ready while it still waits.
    @discardableResult
    func setWaiting(taskID: UUID, reason: String, wakeAt: Date?) throws -> TaskRecord {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        guard record.archivedAt == nil else {
            throw TaskError("Task \(record.title) is archived.")
        }
        // One line: the row shows it, and the wake's line repeats it.
        let reason = reason.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard let reason = taskNonEmpty(reason) else {
            throw TaskError("Say what the task waits for.")
        }
        let since = now()
        if let wakeAt, wakeAt <= since {
            throw TaskError("The wake time has passed. Give a time in the future, or leave the wake out.")
        }
        try saveMergeState(taskID: taskID) {
            $0.waiting = TaskWaiting(on: reason, since: since, wakeAt: wakeAt)
            $0.readyForReviewAt = nil
        }
        startWakeMonitorIfNeeded()
        ToasttyLog.info("Marked a task as waiting", category: .tasks, metadata: [
            "task_id": taskID.uuidString,
            "has_wake": String(wakeAt != nil),
        ])
        return records.record(id: taskID)!
    }

    /// `task.waiting --clear`: the task no longer waits.
    @discardableResult
    func clearWaiting(taskID: UUID) throws -> TaskRecord {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        if record.waiting != nil {
            try saveMergeState(taskID: taskID) { $0.waiting = nil }
        }
        return records.record(id: taskID)!
    }

    /// `task.production-down`: a production service that the task changed
    /// or uses is down, so the task is critical until the mark clears. The
    /// caller checks who may set it. Setting it again for the same service
    /// keeps its time; another service replaces the mark. The coordinator
    /// learns of it from the next pass of the task webhook service, which
    /// counts the change at once.
    @discardableResult
    func setProductionDown(taskID: UUID, service: String, setBy: TaskProductionDown.Setter) throws -> TaskRecord {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        guard record.archivedAt == nil else {
            throw TaskError("Task \(record.title) is archived.")
        }
        // The board knows a task that is Done without a mark of its own,
        // such as one that shipped or finished through its child tasks.
        let stage = board?.items().first { $0.taskID == taskID }?.stage
        guard record.doneAt == nil, record.shippedAt == nil, stage?.isFinished != true else {
            throw TaskError("Task \(record.title) is Done.")
        }
        // One line: rows, the digest and webhook events show it.
        let service = service.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard let service = taskNonEmpty(service) else {
            throw TaskError("Name the service that is down, such as its address.")
        }
        guard service.count <= TaskProductionDown.maximumServiceLength else {
            throw TaskError("The service name is at most \(TaskProductionDown.maximumServiceLength) characters.")
        }
        // The coordinator's digest types it into a terminal.
        guard service.unicodeScalars.allSatisfy({ CharacterSet.controlCharacters.contains($0) == false }) else {
            throw TaskError("The service name must be plain text, without control characters.")
        }
        let since = record.productionDown.flatMap { $0.service == service ? $0.since : nil } ?? now()
        let mark = TaskProductionDown(service: service, since: since, setBy: setBy)
        if record.productionDown != mark {
            try saveMergeState(taskID: taskID) { $0.productionDown = mark }
        }
        ToasttyLog.info("Marked a task's production service down", category: .tasks, metadata: [
            "task_id": taskID.uuidString,
            "set_by": setBy.rawValue,
            "new_outage": String(record.productionDown?.service != service),
        ])
        return records.record(id: taskID)!
    }

    /// `task.production-down --clear`: the service is up again, and the
    /// task is no longer critical.
    @discardableResult
    func clearProductionDown(taskID: UUID) throws -> TaskRecord {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        if record.productionDown != nil {
            try saveMergeState(taskID: taskID) { $0.productionDown = nil }
            ToasttyLog.info("Cleared a task's production-down mark", category: .tasks, metadata: [
                "task_id": taskID.uuidString,
            ])
        }
        return records.record(id: taskID)!
    }

    /// `task.needs-reply`: the agent ends its turn with a question for the
    /// user. The question stays open until answered or withdrawn.
    /// `askingSessionID` is the managed session that ran the command. A question that the
    /// task's own agent asked gets an ID and its conversation, so that a
    /// coordinator's question card can answer it, and only into that
    /// conversation.
    @discardableResult
    func needsReply(
        taskID: UUID, question: String?, approval: Bool = false, fleetChecks: TaskFleetChecks? = nil,
        askingSessionID: String? = nil
    ) throws -> TaskRecord {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        let question = fleetChecks?.question ?? question.flatMap(taskNonEmpty)
        var origin: TaskReplyRequest.Origin?
        if approval {
            guard let question, question.utf8.count <= 2_048 else {
                throw TaskError("An approval question needs a question of at most 2,048 bytes.")
            }
            if fleetChecks != nil, record.release == nil {
                throw TaskError("Only a release task can ask for read-only fleet checks.")
            }
            guard let session = liveAgentSession(of: record, ownAgentOnly: true) else {
                throw TaskError("The task's agent must be running to ask a checked approval question.")
            }
            origin = .init(sessionID: session.sessionID, conversationID: session.nativeConversationID, provider: session.agent.rawValue)
        } else if let askingSessionID, let session = liveAgentSession(of: record, ownAgentOnly: true),
                  session.sessionID == askingSessionID {
            // A question card's answer goes only to the conversation that
            // asked. A question that another caller set has none, and no
            // card answers it.
            origin = .init(sessionID: session.sessionID, conversationID: session.nativeConversationID, provider: session.agent.rawValue)
        }
        let at = now()
        let request = TaskReplyRequest(
            id: origin == nil ? nil : UUID(), askedAt: at, question: question, approvalID: approval ? UUID() : nil,
            fleetChecks: fleetChecks, approvalOrigin: origin
        )
        let endsQuestion = noteQuestionEnds(record, at: at)
        try saveMergeState(taskID: taskID) { saved in
            if saved.lastApprovalAnswer?.delivery == .queued { saved.lastApprovalAnswer?.delivery = .cancelled }
            endsQuestion?(&saved)
            saved.replyRequest = request
        }
        return records.record(id: taskID)!
    }

    /// The task's own agent can explicitly withdraw its open question.
    @discardableResult
    func withdrawReply(taskID: UUID, sessionID: String?) throws -> TaskRecord {
        guard let record = records.record(id: taskID), let sessionID,
              liveAgentSession(of: record, ownAgentOnly: true)?.sessionID == sessionID else {
            throw TaskError("Only the task's active agent can withdraw its question.")
        }
        guard record.replyRequest != nil else { return record }
        let endsQuestion = noteQuestionEnds(record, at: now())
        try saveMergeState(taskID: taskID) {
            if $0.lastApprovalAnswer?.delivery == .queued { $0.lastApprovalAnswer?.delivery = .cancelled }
            endsQuestion?(&$0)
            $0.replyRequest = nil
        }
        return records.record(id: taskID)!
    }

    /// A new turn from the task's agent consumes a delivered wake. It only
    /// closes the question when the user started that turn or an answer was
    /// delivered to this session.
    func clearMarksForNewWork(taskSpaceWorkspaceID workspaceID: UUID, sessionID: String) {
        guard let record = records.record(taskSpaceWorkspaceID: workspaceID),
              let session = liveAgentSession(of: record), session.sessionID == sessionID else { return }
        let startedByChild = noteChildMessageTurnStart(in: session)
        guard record.replyRequest != nil || record.waiting?.wokenAt != nil else { return }
        let request = record.replyRequest
        let answeredInTask: Bool
        if let request, !startedByChild, let typedAt = sessions?.lastUserInputAt(panelID: session.panelID) {
            answeredInTask = typedAt > max(request.askedAt, session.lastTurnEndedAt ?? .distantPast)
                && liveAgentSession(of: record, ownAgentOnly: true)?.sessionID == sessionID
        } else {
            answeredInTask = false
        }
        let cardAnswer = request?.id.flatMap { record.questionAnswer(requestID: $0) }
        let approvalAnswer = record.lastApprovalAnswer
        let answeredByCard = cardAnswer?.sessionID == sessionID
            && (cardAnswer?.delivery == .sent || cardAnswer?.delivery == .sentUnconfirmed)
        let answeredByApproval = approvalAnswer?.questionID == request?.approvalID && approvalAnswer?.sessionID == sessionID
            && (approvalAnswer?.delivery == .sent || approvalAnswer?.delivery == .sentUnconfirmed)
        let closesQuestion = answeredInTask || answeredByCard || answeredByApproval
        guard closesQuestion || record.waiting?.wokenAt != nil else { return }
        let endsQuestion = closesQuestion ? noteQuestionEnds(record, at: now(), answeredInTask: answeredInTask) : nil
        saveOrDefer(taskID: record.id) {
            if closesQuestion {
                if $0.lastApprovalAnswer?.delivery == .queued { $0.lastApprovalAnswer?.delivery = .cancelled }
                endsQuestion?(&$0)
                $0.replyRequest = nil
            }
            if $0.waiting?.wokenAt != nil { $0.waiting = nil }
        }
        ToasttyLog.info("Cleared a task's turn marks for new work", category: .tasks, metadata: [
            "task_id": record.id.uuidString,
            "reply_request": String(closesQuestion),
            "woken_wait": String(record.waiting?.wokenAt != nil),
        ])
    }

    /// `task.mark-done`: the user finished the task by hand. The task space
    /// gets the done mark too, which new work clears again.
    @discardableResult
    func markDone(taskID: UUID) throws -> TaskRecord {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        guard record.archivedAt == nil else {
            throw TaskError("Task \(record.title) is archived.")
        }
        let doneAt = now()
        // A finished task waits on nothing, gets no wake, and is not
        // critical.
        try saveMergeState(taskID: taskID) {
            $0.doneAt = doneAt
            $0.waiting = nil
            $0.productionDown = nil
        }
        if let taskSpaceID = record.taskSpaceWorkspaceID, store.state.workspacesByID[taskSpaceID] != nil {
            _ = store.send(.setWorkspaceDone(workspaceID: taskSpaceID, doneAt: doneAt))
        } else {
            // With its task space already closed, the task's temporary
            // folders can go now.
            scheduleTemporaryFilesPass(for: [taskID])
        }
        return records.record(id: taskID)!
    }

    #if os(Linux)
    @discardableResult
    func requireAgentPromptForCompletion(taskID: UUID) throws -> TaskStage {
        guard let item = board?.items().first(where: { $0.taskID == taskID }),
              item.permitsMarkDoneAtPrompt else {
            throw TaskError("Mark Done is only available when the task's agent is waiting at the prompt.")
        }
        return item.stage
    }
    #endif

    /// What completing the task closes, read before the user confirms.
    struct CompleteCheck: Equatable {
        var hasTaskSpace: Bool
        var agentSessions: Int
        var unsavedDocuments: Int
        /// A worktree that completing leaves in place.
        var worktreePath: String?
    }

    func completeCheck(taskID: UUID) throws -> CompleteCheck {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        let taskSpaceID = record.taskSpaceWorkspaceID.flatMap { store.state.workspacesByID[$0]?.id }
        return CompleteCheck(
            hasTaskSpace: taskSpaceID != nil,
            agentSessions: taskSpaceID.map { sessions?.activeSessions(workspaceID: $0).count ?? 0 } ?? 0,
            unsavedDocuments: taskSpaceID.map { unsavedDocumentCount($0) } ?? 0,
            worktreePath: record.worktree.flatMap { isDirectory($0.path) ? $0.path : nil }
        )
    }

    /// Complete Task in the app: marks the task done, as `task mark-done`
    /// does, then closes its task space, since the person is finished with
    /// it. A worktree stays. Unsaved documents refuse before anything
    /// changes.
    @discardableResult
    func complete(taskID: UUID) throws -> TaskRecord {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        let taskSpaceID = record.taskSpaceWorkspaceID.flatMap { store.state.workspacesByID[$0]?.id }
        if let taskSpaceID, unsavedDocumentCount(taskSpaceID) > 0 {
            throw TaskError("The task space has unsaved documents. Save or close them, then complete the task.")
        }
        #if os(Linux)
        // The agent can start another turn while the confirmation is open.
        let previousStage = try requireAgentPromptForCompletion(taskID: taskID)
        #else
        let previousStage = board?.items().first { $0.taskID == taskID }?.stage
        #endif
        let done = try markDone(taskID: taskID)
        guard let taskSpaceID else { return done }
        let closed = closeFinishedTaskSpace?(taskSpaceID, previousStage) ?? store.send(.closeWorkspace(workspaceID: taskSpaceID))
        guard closed else {
            throw TaskError("Toastty marked \(record.title) done but could not close its task space.")
        }
        flushLayout()
        ToasttyLog.info("Completed a task and closed its task space", category: .tasks, metadata: [
            "task_id": taskID.uuidString,
        ])
        return records.record(id: taskID) ?? done
    }

    // MARK: - Cleanup after a merge

    /// What the merge coordinator reports about a task space's cleanup.
    func mergeCleanupEvent(workspaceID: UUID, event: WorkspaceMergeCoordinator.CleanupEvent) {
        guard let record = records.record(taskSpaceWorkspaceID: workspaceID) else { return }
        switch event {
        case .mergeFailed(let reason, let cause, let head, let base):
            if record.release != nil, record.mergeRequestedAt == nil { return }
            // The acceptance ends with the merge, as with Cancel Merge, so
            // the task no longer shows a merge under way and offers Merge
            // again. The reason stays for `task get`, the task's row, and
            // watches until merged. The cause, the commit and the target let
            // a caller outside the task decide whether to ask for the same
            // merge again.
            saveOrDefer(taskID: record.id) {
                $0.mergeRequestedAt = nil
                $0.mergeFailure = TaskMergeFailure(at: self.now(), reason: reason, cause: cause, head: head, base: base)
            }
            ToasttyLog.info("A task's merge stopped without merging", category: .tasks, metadata: [
                "task_id": record.id.uuidString,
                "reason": reason,
                "cause": cause.rawValue,
            ])
        case .merged(let state):
            // Saved before anything closes, so the task keeps its merge if
            // the cleanup or the app stops partway. A task in a project with
            // `release_tags` is cleaned up now too. Only a merge into the
            // repository's default branch waits in To ship without its task space.
            do {
                try records.save(id: record.id) {
                    $0.mergedAt = $0.mergedAt ?? self.now()
                    $0.mergeCommit = state?.mergeCommit ?? $0.mergeCommit
                    $0.mergeTarget = state?.mergeTarget ?? $0.mergeTarget
                    $0.mergeRequestedAt = $0.mergeRequestedAt ?? self.now()
                    $0.mergeFailure = nil
                    if record.release == nil {
                        $0.cleanup = TaskCleanup(kind: .merge)
                    }
                }
                try records.flush()
            } catch {
                ToasttyLog.warning("Could not save a task's merge before its cleanup", category: .tasks, metadata: [
                    "task_id": record.id.uuidString,
                    "error": error.localizedDescription,
                ])
            }
        case .cleaned(let detail):
            guard record.release == nil else { return }
            records.update(id: record.id) {
                $0.cleanup = TaskCleanup(kind: .merge, stepsDone: [detail], finishedAt: self.now())
            }
        case .stopped(let reason):
            // While the task space is open, the coordinator's stopped
            // request shows the reason and offers the retry. After it
            // closed, only the record can.
            let recordShowsReason = record.release == nil && store.state.workspacesByID[workspaceID] == nil
            saveOrDefer(taskID: record.id) {
                $0.countCleanupStop()
                guard recordShowsReason else { return }
                var cleanup = $0.cleanup ?? TaskCleanup(kind: .merge)
                cleanup.problem = reason
                $0.cleanup = cleanup
            }
        case .dropped(let canceledPullRequest):
            guard record.release == nil else { return }
            // The user kept the task space (Don't Clean Up), or new work
            // started there after the merge. Either way the cleanup is over,
            // so a later answer from GitHub does not start it again; Archive
            // still closes the task.
            guard var cleanup = record.cleanup else {
                if let canceledPullRequest {
                    saveOrDefer(taskID: record.id) {
                        $0.droppedMergeCleanupPullRequestURL = canceledPullRequest.url.lowercased()
                    }
                }
                return
            }
            guard cleanup.kind == .merge, cleanup.finishedAt == nil else { return }
            cleanup.stepsDone.append("left the task space open")
            cleanup.problem = nil
            cleanup.finishedAt = now()
            let finished = cleanup
            records.update(id: record.id) { $0.cleanup = finished }
        }
    }

    /// Cleans up the task spaces whose pull request merged on GitHub, which
    /// counts as the user's acceptance, when no merge or cleanup ran for it.
    /// The task has a worktree on its own branch, or was adopted from an
    /// older space. Without a saved checkout, only an absent worktree
    /// permits cleanup. The script checks an existing worktree is clean at
    /// the merged head. An agent in a turn does not stop it: the cleanup
    /// waits for the hold and for the turn to end, as after a merge
    /// Toastty ran, and new work in the task space ends it. A task in a
    /// project with `release_tags` is cleaned up the same way and waits in
    /// To ship without its task space.
    func cleanUpMergedTasks(_ taskIDs: [UUID]) {
        guard let merges else { return }
        for taskID in taskIDs {
            guard let record = records.record(id: taskID),
                  record.archivedAt == nil,
                  record.release == nil,
                  record.cleanup == nil,
                  record.worktree != nil || record.source == .adopted,
                  record.worktree?.isDetached != true,
                  let taskSpaceID = record.taskSpaceWorkspaceID,
                  store.state.workspacesByID[taskSpaceID] != nil,
                  merges.request(workspaceID: taskSpaceID) == nil,
                  let target = try? mergeTarget(record, afterMerge: true),
                  record.droppedMergeCleanupPullRequestURL != target.pullRequest.url.lowercased() else { continue }
            records.update(id: taskID) { $0.cleanup = TaskCleanup(kind: .merge) }
            merges.cleanUpAfterMerge(
                workspaceID: taskSpaceID, pullRequest: target.pullRequest, repoPath: target.repoPath,
                requiresAbsentWorktree: record.worktree == nil
            )
            ToasttyLog.info("Cleaning up a task merged on GitHub", category: .tasks, metadata: ["task_id": taskID.uuidString])
        }
    }

    /// "Clean up": tries a stopped cleanup again.
    func retryCleanup(taskID: UUID) throws {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        if let taskSpaceID = record.taskSpaceWorkspaceID,
           let request = merges?.request(workspaceID: taskSpaceID),
           case .failed = request.phase {
            merges?.retryCleanup(workspaceID: taskSpaceID, afterMerge: record.mergedAt != nil)
            return
        }
        guard let cleanup = record.cleanup, cleanup.problem != nil else {
            throw TaskError("Task \(record.title) has no stopped cleanup.")
        }
        switch cleanup.kind {
        case .merge:
            guard let taskSpaceID = record.taskSpaceWorkspaceID, store.state.workspacesByID[taskSpaceID] != nil else {
                // The user closed the task space; its worktree and local
                // branch go the way an archive removes them.
                startTeardown(taskID: taskID, kind: .merge, options: TaskArchiveOptions())
                return
            }
            guard agentInTurn(workspaceID: taskSpaceID) == false else {
                throw TaskError("The agent is still working. Clean up once its turn ends.")
            }
            if cleanup.removesWorktreeDirectly == true {
                startTeardown(taskID: taskID, kind: .merge, options: TaskArchiveOptions())
                return
            }
            try saveMergeState(taskID: taskID) { $0.cleanup = nil }
            cleanUpMergedTasks([taskID])
        case .archive:
            startTeardown(taskID: taskID, kind: .archive, options: lastArchiveOptions(record))
        case .release:
            guard record.release?.completion != nil else {
                throw TaskError("This release has no completion report. Archive it when its work is over.")
            }
            guard releaseHasOutstandingWork(record) == false else {
                throw TaskError("This release still has work outstanding. Clean up after it finishes.")
            }
            startTeardown(taskID: taskID, kind: .release, options: TaskArchiveOptions())
        }
    }

    /// "Close Task Space": the cleanup Toastty holds for a day after the
    /// merge runs now.
    func cleanUpHeldTaskSpaceNow(taskID: UUID) throws {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        guard let taskSpaceID = record.taskSpaceWorkspaceID, let merges else {
            throw TaskError("\(record.title) has no task space to close.")
        }
        try merges.cleanUpHeldTaskSpaceNow(workspaceID: taskSpaceID)
    }

    /// The user closed the task space of a merged task before its cleanup
    /// did: removes the worktree and the local branch the merge's cleanup
    /// would have removed, with an archive's checks, so uncommitted files
    /// and commits on no remote branch stay. The branch on GitHub stays.
    /// A cleanup that closes the task space itself is still running then,
    /// so it is left alone.
    func mergedTaskSpaceClosed(workspaceID: UUID) {
        guard store.state.workspacesByID[workspaceID] == nil,
              let record = records.record(taskSpaceWorkspaceID: workspaceID),
              record.release == nil, record.mergedAt != nil, record.archivedAt == nil,
              let worktree = record.worktree, worktree.isDetached == false,
              isDirectory(worktree.path),
              cleanupTasks[record.id] == nil,
              merges?.request(workspaceID: workspaceID) == nil else { return }
        ToasttyLog.info("Removing the worktree of a merged task whose task space closed", category: .tasks, metadata: [
            "task_id": record.id.uuidString,
        ])
        startTeardown(taskID: record.id, kind: .merge, options: TaskArchiveOptions())
    }

    /// "Keep As Is": the user leaves what a stopped cleanup left behind.
    /// The cleanup counts as finished, so a later answer from GitHub does
    /// not start it again.
    func dismissCleanup(taskID: UUID) throws {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        if let taskSpaceID = record.taskSpaceWorkspaceID,
           case .failed? = merges?.request(workspaceID: taskSpaceID)?.phase {
            // The drop event marks the merge's cleanup finished.
            merges?.cancelCleanup(workspaceID: taskSpaceID)
            if records.record(id: taskID)?.cleanup == nil {
                try saveMergeState(taskID: taskID) {
                    $0.cleanup = TaskCleanup(kind: .merge, stepsDone: ["left the task space open"], finishedAt: self.now())
                }
            }
            return
        }
        guard var cleanup = record.cleanup, cleanup.problem != nil else {
            throw TaskError("Task \(record.title) has no stopped cleanup.")
        }
        cleanup.stepsDone.append("left the rest as it was")
        cleanup.problem = nil
        cleanup.finishedAt = now()
        let finished = cleanup
        try saveMergeState(taskID: taskID) { $0.cleanup = finished }
    }

    // MARK: - Helpers

    /// `afterMerge` is for the cleanup that follows a merge made on GitHub.
    func mergeTarget(_ record: TaskRecord, afterMerge: Bool = false) throws -> MergeTarget {
        guard record.archivedAt == nil else {
            throw TaskError("Task \(record.title) is archived.")
        }
        if let release = record.release, release.completion != nil || record.doneAt != nil || record.shippedAt != nil {
            throw TaskError("Release task \(record.title) has finished.")
        }
        guard afterMerge || record.mergedAt == nil else {
            throw TaskError("Task \(record.title) has merged.")
        }
        guard let taskSpaceID = record.taskSpaceWorkspaceID,
              let workspace = store.state.workspacesByID[taskSpaceID] else {
            throw TaskError("The task space of \(record.title) is closed.")
        }
        guard let pullRequest = TaskBoard.confirmedPullRequestLink(for: record, in: workspace) else {
            if record.release != nil {
                throw TaskError("Link the preparation pull request from a managed session in \(record.title)'s task space before merging.")
            }
            throw TaskError("Task \(record.title) has no pull request. Its task space needs a github-pr annotation with the pull request URL.")
        }
        let repoPath: String
        if let worktree = record.worktree, isDirectory(worktree.path) {
            repoPath = worktree.path
        } else if afterMerge, let worktree = record.worktree, worktree.isDetached == false,
                  isDirectory(worktree.checkoutRoot) {
            repoPath = worktree.checkoutRoot
        } else if afterMerge, let root = record.projectRoot, isDirectory(root) {
            // A restored pane can fall back outside Git after its worktree
            // was removed. The script resolves the PR's checkout from here.
            repoPath = root
        } else if let directory = Self.firstTerminalDirectory(in: workspace, fileManager: fileManager) {
            repoPath = directory
        } else {
            throw TaskError("Toastty could not find the checkout of \(record.title).")
        }
        return MergeTarget(taskSpaceID: taskSpaceID, pullRequest: pullRequest, repoPath: repoPath)
    }

    /// Whether any agent in the workspace is working or waiting for an
    /// approval.
    func agentInTurn(workspaceID: UUID) -> Bool {
        sessions?.activeSessions(workspaceID: workspaceID).contains { $0.isInTurn } ?? false
    }

    @discardableResult
    private func startMerge(
        _ record: TaskRecord, target: MergeTarget, expectedHead: String?, allowsFailingChecks: Bool = false
    ) throws -> (record: TaskRecord, answer: Task<WorkspaceMergeCoordinator.MergeAnswer, Never>) {
        guard let merges else {
            throw TaskError("Merging is not available in this Toastty instance.")
        }
        if let request = merges.request(workspaceID: target.taskSpaceID) {
            switch request.phase {
            case .failed:
                break
            case .merging, .awaitingChecks, .awaitingMerge, .cleaningUp, .closing:
                throw TaskError("A merge of \(record.title) is already under way.")
            case .holdingCleanup:
                throw TaskError("\(record.title) has merged.")
            }
        }
        // A merge that Toastty starts ends a wait, such as one for another
        // pull request to merge first: what the task shows next is this
        // merge, or why it stopped. A merge prompt that still waits for the
        // agent is not needed any more.
        let startedAt = now()
        try saveMergeState(taskID: record.id) {
            $0.apply(.dropped)
            $0.mergeRequestedAt = $0.mergeRequestedAt ?? startedAt
            $0.mergeCancelledAt = nil
            $0.mergeFailure = nil
            $0.waiting = nil
        }
        mergeDeliveryTasks.removeValue(forKey: record.id)?.cancel()
        mergeDraftReleases[record.id] = nil
        refreshMergePromptDraftNotices()
        guard let answer = merges.merge(
            workspaceID: target.taskSpaceID,
            pullRequest: target.pullRequest,
            repoPath: target.repoPath,
            thenCleanUp: record.release == nil,
            releasePreparation: record.release != nil,
            expectedHead: expectedHead,
            allowsFailingChecks: allowsFailingChecks
        ) else {
            throw TaskError("A merge of \(record.title) is already under way.")
        }
        ToasttyLog.info("Merging a task", category: .tasks, metadata: [
            "task_id": record.id.uuidString,
            "pull_request": String(target.pullRequest.number),
            "expected_head": expectedHead ?? "",
            "allows_failing_checks": String(allowsFailingChecks),
        ])
        return (records.record(id: record.id) ?? record, answer)
    }

    /// A cancelled merge stays cancelled for every agent turn that started
    /// before the cancel: the task's own agent that was checking it, and a
    /// coordinating task merging its children. A turn that started after
    /// the cancel, such as the user saying "merge it", may merge. A caller
    /// outside Toastty has no turn and is not held back.
    /// `task.merge` records the user's acceptance itself, so it runs only
    /// from an agent session in the task's own task space, where the merge
    /// skill runs, or in its parent task's task space, which merges its
    /// child tasks. Any agent there counts: the merge prompt can start the
    /// agent in a new tab, and a relaunch restores sessions with new IDs.
    /// Callers outside, such as a shell or an outside coordinator, ask for
    /// the merge with `task.request-merge`, so the task's agent checks it
    /// first. The caller's session comes from the CLI's environment, so this
    /// prevents mistakes, not a process that claims a session.
    private func checkMergeCaller(_ record: TaskRecord, caller: TaskCaller) throws {
        if let callerWorkspaceID = caller.workspaceID {
            if callerWorkspaceID == record.taskSpaceWorkspaceID { return }
            if record.release == nil, let parentID = record.parentTaskID,
               callerWorkspaceID == records.record(id: parentID)?.taskSpaceWorkspaceID {
                return
            }
        }
        if record.release != nil {
            throw TaskError("task merge for a release runs from a managed session in its own task space.")
        }
        throw TaskError(
            "task merge runs from an agent in the task's task space or its parent task's. "
                + "To accept the merge, run: toastty task request-merge \(record.id.uuidString)"
        )
    }

    private func checkNotCancelled(_ record: TaskRecord, caller: TaskCaller) throws {
        guard let cancelledAt = record.mergeCancelledAt, let callerSessionID = caller.sessionID else { return }
        if let turnStartedAt = sessions?.session(callerSessionID)?.turnStartedAt, turnStartedAt > cancelledAt {
            return
        }
        throw TaskError("The user cancelled this merge. Do not merge unless the user asks again.")
    }

    /// What Merge sends, and the same message for an agent that Toastty
    /// knows did not get its skills.
    struct MergePrompt {
        var text: String
        var withoutSkills: String

        /// The message for `session`.
        @MainActor
        func text(for session: TaskSessionInfo, launcher: (any TaskAgentLaunching)?) -> String {
            launcher?.lacksShippedSkills(sessionID: session.sessionID) == true ? withoutSkills : text
        }
    }

    /// One Merge's prompt on its way to the task's agent.
    struct MergePromptDelivery {
        var prompt: MergePrompt
        var taskID: UUID
        var target: MergeTarget
        /// When the user asked: `TaskMergePromptWait.since` of this request.
        var requestedAt: Date
        var onStart: @MainActor () -> Void
    }

    /// Sends the merge prompt when the task's agent has an open prompt, or
    /// starts an agent for it when none runs. Throws when the first try to
    /// type it failed, so the caller can say why at once. Otherwise the
    /// prompt waits, with its reason in `mergePromptWait`, until the agent
    /// takes it, the user cancels, or `mergePromptTurnTimeout` passes,
    /// which records why in `mergeFailure`.
    private func startMergePromptDelivery(_ delivery: MergePromptDelivery) throws {
        guard let record = records.record(id: delivery.taskID) else { return }
        guard liveAgentSession(of: record) != nil else {
            try launchMergeAgent(delivery, record: record)
            return
        }
        switch attemptMergePrompt(delivery) {
        case .finished: return
        case .failed(let error): throw error
        case .waiting: break
        }
        let timeout = mergePromptTurnTimeout
        let taskID = delivery.taskID
        setMergeDelivery(for: delivery, Task { [weak self] in
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while Task.isCancelled == false, clock.now < deadline {
                try? await Task.sleep(until: min(deadline, clock.now.advanced(by: .seconds(1))), clock: clock)
                guard Task.isCancelled == false, let self else { return }
                switch self.attemptMergePrompt(delivery) {
                case .waiting:
                    continue
                case .finished:
                    self.endMergeDelivery(delivery)
                    return
                case .failed(let error):
                    self.endMergeDelivery(delivery)
                    self.mergePromptNotDelivered(delivery, reason: error.localizedDescription)
                    return
                }
            }
            guard Task.isCancelled == false, let self else { return }
            self.endMergeDelivery(delivery)
            let hold = self.records.record(id: taskID)?.mergePromptWait
            self.mergePromptNotDelivered(delivery, reason: Self.mergePromptTimeoutReason(hold, timeout: timeout))
        })
    }

    /// Keeps the task that delivers `delivery`'s prompt, so Cancel Merge
    /// and a new Merge can stop it.
    private func setMergeDelivery(for delivery: MergePromptDelivery, _ task: Task<Void, Never>) {
        mergeDeliveryTasks[delivery.taskID] = task
        mergeDeliveryRequestTimes[delivery.taskID] = delivery.requestedAt
    }

    /// Forgets the task that delivered `delivery`'s prompt, unless a newer
    /// Merge's task took its place.
    private func endMergeDelivery(_ delivery: MergePromptDelivery) {
        guard mergeDeliveryRequestTimes[delivery.taskID] == delivery.requestedAt else { return }
        mergeDeliveryTasks[delivery.taskID] = nil
        mergeDeliveryRequestTimes[delivery.taskID] = nil
    }

    private enum MergePromptAttempt {
        /// The prompt still waits; `mergePromptWait` says why.
        case waiting
        /// The agent has the prompt, or this request ended.
        case finished
        /// Typing the prompt failed.
        case failed(any Error)
    }

    /// One try to type the merge prompt at the agent's open prompt.
    private func attemptMergePrompt(_ delivery: MergePromptDelivery) -> MergePromptAttempt {
        let taskID = delivery.taskID
        guard let record = records.record(id: taskID),
              record.mergePromptWait?.since == delivery.requestedAt else {
            // Another change ended this wait, such as a new pull request link.
            refreshMergePromptDraftNotices()
            return .finished
        }
        guard let session = liveAgentSession(of: record) else {
            mergePromptNotDelivered(
                delivery, reason: "the task's agent stopped before it got the merge prompt. Press Merge again to start it"
            )
            return .finished
        }
        // A turn that an error ended leaves the agent at its prompt too.
        var availability = automaticPromptAvailability(for: session, rest: .reportedOrStopped)
        if case .held(.possibleDraft, let typedAt) = availability, let confirmed = mergeDraftReleases[taskID] {
            if confirmed == typedAt {
                availability = automaticPromptAvailability(
                    for: session, rest: .reportedOrStopped, confirmedEmptyDraft: true
                )
            } else {
                // The user typed again after saying the prompt was empty.
                mergeDraftReleases[taskID] = nil
            }
        }
        switch availability {
        case .held(let hold, let typedAt):
            if record.mergePromptWait?.hold != hold || record.mergePromptWait?.typedAt != typedAt {
                records.update(id: taskID) { $0.apply(.held(hold, typedAt: typedAt)) }
            }
            refreshMergePromptDraftNotices()
            return .waiting
        case .open(let turnEnd):
            mergeDraftReleases[taskID] = nil
            do {
                try submitTaskMessage(
                    delivery.prompt.text(for: session, launcher: launcher), to: session, for: record,
                    automaticPromptTurnEnd: turnEnd
                )
            } catch {
                return .failed(error)
            }
            records.update(id: taskID) { $0.apply(.delivered(at: self.now())) }
            refreshMergePromptDraftNotices()
            delivery.onStart()
            return .finished
        }
    }

    /// Why a merge prompt that waited until `timeout` stopped.
    static func mergePromptTimeoutReason(_ wait: TaskMergePromptWait?, timeout: Duration) -> String {
        let hold = wait.map(TaskBoardPresentation.mergePromptHoldPhrase) ?? "the agent's prompt was not free"
        return "the merge prompt waited \(spanPhrase(timeout)) and never reached the agent: \(hold)"
    }

    /// Why a merge stopped whose new agent did not begin within `timeout`.
    static func mergeAgentStartTimeoutReason(timeout: Duration) -> String {
        "the agent that Toastty started for the merge did not begin it in \(spanPhrase(timeout)). "
            + "It may wait for a login or a folder-trust answer in its terminal"
    }

    private static func spanPhrase(_ duration: Duration) -> String {
        let seconds = Int(duration.components.seconds)
        return seconds >= 120 ? "\(seconds / 60) minutes" : "\(seconds) seconds"
    }

    /// The panels whose agent's merge prompt waits for typing that can
    /// still be at the prompt, for the terminal's banner.
    func refreshMergePromptDraftNotices() {
        var notices: [UUID: TaskMergePromptDraftNotice] = [:]
        for record in records.records {
            guard let wait = record.mergePromptWait, wait.hold == .possibleDraft,
                  let session = liveAgentSession(of: record) else { continue }
            notices[session.panelID] = TaskMergePromptDraftNotice(
                taskID: record.id, requestedAt: wait.since, typedAt: wait.typedAt
            )
        }
        if mergePromptDraftNotices != notices { mergePromptDraftNotices = notices }
    }

    /// Starts the task's agent in a new terminal tab in its checkout, with
    /// the merge prompt as its first message.
    private func launchMergeAgent(_ delivery: MergePromptDelivery, record: TaskRecord) throws {
        guard let launcher else {
            throw TaskError("The agent launcher is not available.")
        }
        let config = try? configLoader()
        guard let profileID = record.resolved?.agent ?? config?.defaults.agent else {
            throw TaskError("No agent runs in the task space, and tasks.toml names no default agent to start.")
        }
        let model = record.resolved?.agent == profileID ? record.resolved?.model : config?.defaults.model
        let effort = record.resolved?.agent == profileID ? record.resolved?.effort : config?.defaults.effort
        let target = delivery.target
        guard let panelID = reusablePanel(in: target.taskSpaceID, preferred: UUID(), directory: target.repoPath) else {
            throw TaskError("Toastty could not open a terminal in the task space.")
        }
        let taskID = record.id
        let requestedAt = delivery.requestedAt
        let prompt = delivery.prompt
        records.update(id: taskID) { $0.apply(.held(.agentStarting, typedAt: nil)) }
        setMergeDelivery(for: delivery, Task { [weak self] in
            guard let self else { return }
            let launch: AgentLaunchResult
            do {
                launch = try await Self.launchWhenTerminalIsReady(timeout: self.terminalReadinessTimeout) {
                    try await launcher.launchTask(
                        profileID: profileID,
                        workspaceID: target.taskSpaceID,
                        panelID: panelID,
                        cwd: target.repoPath,
                        model: model,
                        reasoningEffort: effort,
                        initialPrompt: prompt.text,
                        initialPromptWithoutSkills: Self.promptWithoutSkills(prompt.text, prompt.withoutSkills),
                        parentSessionID: nil,
                        forkFromSessionID: nil,
                        scopedWorkspaceIDs: record.creatorScope.map { $0.union([target.taskSpaceID]) },
                        // The launch prepares for a while; a Cancel Merge in
                        // that time stops it before the prompt is typed.
                        beforeDispatch: { [weak self] in
                            guard Task.isCancelled == false,
                                  self?.records.record(id: taskID)?.mergePromptWait?.since == requestedAt else {
                                throw CancellationError()
                            }
                        }
                    )
                }
            } catch {
                if error is CancellationError { return }
                self.endMergeDelivery(delivery)
                self.mergePromptNotDelivered(delivery, reason: Self.launchFailureReason(for: error))
                return
            }
            await self.waitForMergeAgentStart(sessionID: launch.sessionID, delivery: delivery)
        })
    }

    /// The launch only typed the agent's command, with the merge prompt as
    /// its first message. The agent has the prompt once it reports its
    /// conversation; it can also exit first, or wait for a login or a
    /// folder-trust answer, and then the merge stops with that reason.
    private func waitForMergeAgentStart(sessionID: String, delivery: MergePromptDelivery) async {
        let taskID = delivery.taskID
        let deadline = ContinuousClock.now.advanced(by: mergePromptTurnTimeout)
        while Task.isCancelled == false, records.record(id: taskID)?.mergePromptWait?.since == delivery.requestedAt {
            guard let session = sessions?.session(sessionID), session.isActive else {
                endMergeDelivery(delivery)
                mergePromptNotDelivered(
                    delivery, reason: "the agent that Toastty started for the merge exited before it began. Press Merge again"
                )
                return
            }
            if session.nativeConversationID != nil {
                endMergeDelivery(delivery)
                records.update(id: taskID) { $0.apply(.delivered(at: self.now())) }
                refreshMergePromptDraftNotices()
                delivery.onStart()
                return
            }
            guard ContinuousClock.now < deadline else {
                endMergeDelivery(delivery)
                mergePromptNotDelivered(delivery, reason: Self.mergeAgentStartTimeoutReason(timeout: mergePromptTurnTimeout))
                return
            }
            try? await Task.sleep(for: timing.pollInterval)
        }
        endMergeDelivery(delivery)
    }

    /// The prompt never reached an agent, so nothing checks the merge: the
    /// task records why, and shows it.
    private func mergePromptNotDelivered(_ delivery: MergePromptDelivery, reason: String) {
        let at = now()
        records.update(id: delivery.taskID) {
            guard $0.mergePromptWait?.since == delivery.requestedAt else { return }
            $0.apply(.notDelivered(at: at, reason: reason))
        }
        mergeDraftReleases[delivery.taskID] = nil
        refreshMergePromptDraftNotices()
        ToasttyLog.warning("A task's merge prompt was not delivered", category: .tasks, metadata: [
            "task_id": delivery.taskID.uuidString,
            "reason": reason,
        ])
    }

    func saveMergeState(taskID: UUID, _ body: (inout TaskRecord) -> Void) throws {
        do {
            try records.save(id: taskID, body)
        } catch {
            throw TaskError("Toastty could not save the task: \(error.localizedDescription)")
        }
    }
}

/// Lets the first of two racing tasks resume a continuation.
@MainActor
private final class FirstAnswer {
    private var isClaimed = false

    func claim() -> Bool {
        guard isClaimed == false else { return false }
        isClaimed = true
        return true
    }
}
