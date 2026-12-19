import CoreState
import Foundation
import Testing

struct TaskRecordTests {
    @Test
    func defaultTitleIsTheFirstNonEmptyLine() {
        #expect(TaskRecord.defaultTitle(for: "\n  Fix the unread dot  \nmore detail") == "Fix the unread dot")
        #expect(TaskRecord.defaultTitle(for: " \n\t\n") == nil)
        let long = String(repeating: "word ", count: 40)
        let title = TaskRecord.defaultTitle(for: long)
        #expect(title?.count ?? 0 <= TaskRecord.maximumTitleLength)
        #expect(title?.hasSuffix("…") == true)
    }

    @Test
    func slugsAreLowercaseWordsWithinTheLimit() {
        #expect(TaskRecord.sanitizedSlug("Billing page shows the OLD plan!") == "billing-page-shows-the-old-plan")
        #expect(TaskRecord.sanitizedSlug("日本語 only") == "only")
        #expect(TaskRecord.sanitizedSlug("!!!") == nil)
        let slug = TaskRecord.sanitizedSlug(String(repeating: "abcdefgh ", count: 10))
        #expect((slug?.count ?? 0) <= TaskRecord.maximumSlugLength)
        #expect(slug?.hasSuffix("-") == false)
    }

    @Test
    func uniqueSlugAddsANumber() {
        #expect(TaskRecord.uniqueSlug("fix-dot", taken: []) == "fix-dot")
        #expect(TaskRecord.uniqueSlug("fix-dot", taken: ["fix-dot", "fix-dot-2"]) == "fix-dot-3")
        let full = String(repeating: "a", count: 19) + "-" + String(repeating: "b", count: 20)
        let unique = TaskRecord.uniqueSlug(full, taken: [full])
        #expect(unique.count <= TaskRecord.maximumSlugLength)
        #expect(unique.contains("--") == false)
    }

    @Test
    func promptKeepsTextAndFilesAfterTheFirstPrompt() {
        let prompt = TaskPrompt.compose(
            firstPrompt: "Fix it. Start work at once.",
            text: "Composer keeps a blank line",
            attachmentPaths: ["/tmp/a.png", "/tmp/b c.pdf"]
        )
        #expect(prompt == """
        Fix it. Start work at once.

        The task, as written:

        Composer keeps a blank line

        Attached files:
        - /tmp/a.png
        - /tmp/b c.pdf

        \(TaskPrompt.coordinatorLine)

        \(TaskPrompt.replyLine)
        """)
    }

    @Test
    func promptWithoutFirstPromptIsTheTextAlone() {
        // The text keeps its own spacing, such as indented code.
        #expect(TaskPrompt.compose(firstPrompt: nil, text: "    let x = 1\n", attachmentPaths: [])
            == "    let x = 1\n\n\n\(TaskPrompt.coordinatorLine)\n\n\(TaskPrompt.replyLine)")
        #expect(TaskPrompt.compose(firstPrompt: "Same", text: "Same", attachmentPaths: []) == "Same\n\n\(TaskPrompt.coordinatorLine)\n\n\(TaskPrompt.replyLine)")
    }

    @Test
    func startSkillLineComesFirst() {
        let worktree = TaskOperation.Worktree(path: "/w/fix", branch: "fix/composer", checkoutRoot: "/r", added: true)
        #expect(TaskPrompt.compose(skill: "task-start", firstPrompt: nil, text: "Fix it", attachmentPaths: []) == """
        Use the task-start skill.

        Fix it

        \(TaskPrompt.coordinatorLine)

        \(TaskPrompt.replyLine)
        """)
        // Before the worktree line and the caller's first prompt.
        #expect(TaskPrompt.compose(
            skill: "task-start",
            firstPrompt: "Start with the views.",
            text: "Fix it",
            attachmentPaths: [],
            worktree: worktree
        ) == """
        Use the task-start skill.

        You are in the git worktree /w/fix, on branch fix/composer.

        Start with the views.

        The task, as written:

        Fix it

        \(TaskPrompt.coordinatorLine)

        \(TaskPrompt.replyLine)
        """)
    }

    @Test
    func startPromptFollowsTheWorktreeAndTheShippedSkillDropsTheReplyLine() {
        let worktree = TaskOperation.Worktree(path: "/w/fix", branch: "fix/composer", checkoutRoot: "/r", added: true)
        #expect(TaskPrompt.compose(
            skill: TaskPrompt.defaultStartSkill,
            startPrompt: "Ask for a review first.",
            firstPrompt: "Start with the views.",
            text: "Fix it",
            attachmentPaths: [],
            worktree: worktree
        ) == """
        Use the toastty-task-start skill.

        You are in the git worktree /w/fix, on branch fix/composer.

        Ask for a review first.

        Start with the views.

        The task, as written:

        Fix it
        """)

        // A fresh session that continues a move gets the same start prompt.
        let record = TaskRecord(
            createdAt: Date(),
            text: "Fix it",
            title: "Fix it",
            slug: "fix-it",
            source: .cli,
            resolved: TaskFields(agent: "cursor", skill: TaskPrompt.defaultStartSkill, startPrompt: "Ask for a review first.")
        )
        let fresh = TaskPrompt.movedToWorktree(record: record, worktree: worktree, base: nil, forked: false)
        #expect(fresh.hasSuffix("cannot continue.\n\nAsk for a review first.\n\nFix it"))
    }

    @Test
    func onlyAFreshMovedSessionGetsTheStartSkillAgain() {
        let worktree = TaskOperation.Worktree(path: "/w/fix", branch: "fix/composer", checkoutRoot: "/r", added: true)
        let record = TaskRecord(
            createdAt: Date(),
            text: "Fix it",
            title: "Fix it",
            slug: "fix-it",
            source: .cli,
            resolved: TaskFields(agent: "cursor", skill: "task-start")
        )
        let fresh = TaskPrompt.movedToWorktree(record: record, worktree: worktree, base: nil, forked: false)
        #expect(fresh.hasPrefix("Use the task-start skill.\n\nYou are in the git worktree /w/fix"))
        #expect(fresh.hasSuffix("cannot continue.\n\nFix it\n\n\(TaskPrompt.coordinatorLine)\n\n\(TaskPrompt.replyLine)"))
        let forked = TaskPrompt.movedToWorktree(record: record, worktree: worktree, base: nil, forked: true)
        #expect(forked.contains("skill") == false)
    }

    @Test(arguments: [
        (nil, nil, "Use the toastty-task-merge skill.\n\nThe user accepted URL for merging."),
        ("my-merge", nil, "Use the my-merge skill.\n\nThe user accepted URL for merging."),
        (nil, "Use worktree-done.", "Use worktree-done.\n\nThe user accepted URL for merging."),
        ("my-merge", "Wait for CI.", "Use the my-merge skill.\n\nWait for CI.\n\nThe user accepted URL for merging."),
    ] as [(String?, String?, String)])
    func mergeMessageForEachSetting(skill: String?, prompt: String?, expected: String) {
        #expect(TaskPrompt.merge(skill: skill, prompt: prompt, pullRequestURL: "URL") == expected)
    }

    /// An agent that Toastty knows did not get its skills: a skill that
    /// Toastty ships comes with the path of its instructions, and the first
    /// message keeps the coordinator and reply lines.
    @Test
    func messagesToAnAgentWithoutItsSkillsSayWhereTheShippedSkillIs() {
        let missing = TaskPrompt.SkillDelivery.missing(shippedSkillFiles: [
            "toastty-task-start": "/App/skills/toastty-task-start/SKILL.md",
            "toastty-task-merge": "/App/skills/toastty-task-merge/SKILL.md",
        ])
        let worktree = TaskOperation.Worktree(path: "/w/fix", branch: "fix/composer", checkoutRoot: "/r", added: true)
        #expect(TaskPrompt.compose(
            skill: TaskPrompt.defaultStartSkill,
            firstPrompt: nil,
            text: "Fix it",
            attachmentPaths: [],
            worktree: worktree,
            skills: missing
        ) == """
        Use the toastty-task-start skill.

        Toastty could not give this session its skills. The toastty-task-start skill's instructions are in /App/skills/toastty-task-start/SKILL.md: read that file and follow it.

        You are in the git worktree /w/fix, on branch fix/composer.

        Fix it

        \(TaskPrompt.coordinatorLine)

        \(TaskPrompt.replyLine)
        """)
        #expect(TaskPrompt.merge(skill: nil, prompt: nil, pullRequestURL: "URL", skills: missing) == """
        Use the toastty-task-merge skill.

        Toastty could not give this session its skills. The toastty-task-merge skill's instructions are in /App/skills/toastty-task-merge/SKILL.md: read that file and follow it.

        The user accepted URL for merging.
        """)
        // A skill Toastty does not ship has no known file; the first message
        // already carries the coordinator and reply lines.
        let custom = TaskPrompt.compose(skill: "my-start", firstPrompt: nil, text: "Fix it", attachmentPaths: [], skills: missing)
        #expect(custom == TaskPrompt.compose(skill: "my-start", firstPrompt: nil, text: "Fix it", attachmentPaths: []))
        #expect(TaskPrompt.merge(skill: "my-merge", prompt: nil, pullRequestURL: "URL", skills: missing)
            == "Use the my-merge skill.\n\nThe user accepted URL for merging.")

        // A fresh session that continues a move, and a fork.
        let record = TaskRecord(
            createdAt: Date(),
            text: "Fix it",
            title: "Fix it",
            slug: "fix-it",
            source: .cli,
            resolved: TaskFields(agent: "claude", skill: TaskPrompt.defaultStartSkill)
        )
        let moved = TaskPrompt.movedToWorktree(record: record, worktree: worktree, base: nil, forked: false, skills: missing)
        #expect(moved.contains("instructions are in /App/skills/toastty-task-start/SKILL.md"))
        #expect(moved.hasSuffix("\(TaskPrompt.coordinatorLine)\n\n\(TaskPrompt.replyLine)"))
        let forked = TaskPrompt.forkedTask(
            record: record,
            taskSpaceWorkspaceID: UUID(),
            sourceWorkspaceID: nil,
            worktree: worktree,
            base: nil,
            parent: nil,
            skills: missing
        )
        #expect(forked.contains("instructions are in /App/skills/toastty-task-start/SKILL.md"))
        #expect(forked.hasSuffix(TaskPrompt.replyLine))
    }

    @Test
    func recordRoundTripsThroughJSON() throws {
        var record = TaskRecord(
            clientRequestID: "req-1",
            createdAt: Date(timeIntervalSince1970: 1_000),
            text: "Fix it",
            attachments: [TaskAttachment(path: "/a/b.png", displayName: "b.png")],
            title: "Fix it",
            slug: "fix-it",
            source: .agent(sessionID: "s1"),
            pinned: TaskFields(agent: "codex", skill: "toastty-release"),
            resolved: TaskFields(agent: "codex", model: "gpt-6.1-sol", effort: "high", skill: "task-start"),
            workspaceID: UUID(),
            projectRoot: "/repo",
            setup: .setupFailed(reason: "boom"),
            operation: TaskOperation(
                taskSpace: .init(workspaceID: UUID(), panelID: UUID()),
                agentLaunch: .init(sessionID: "s2", at: Date(timeIntervalSince1970: 2_000))
            )
        )
        // A record without a reply request, as saved before it existed,
        // leaves the key out.
        #expect(String(decoding: try JSONEncoder().encode(record), as: UTF8.self).contains("replyRequest") == false)
        // So does one without an external reference, so older records load.
        #expect(String(decoding: try JSONEncoder().encode(record), as: UTF8.self).contains("externalRef") == false)
        record.replyRequest = TaskReplyRequest(askedAt: Date(timeIntervalSince1970: 3_000), question: "Which option?")
        record.externalRef = TaskExternalRef(id: "github:acme/toastty#123", url: "https://github.com/acme/toastty/issues/123")
        let data = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(TaskRecord.self, from: data) == record)
        #expect(record.taskSpaceWorkspaceID == record.operation.taskSpace?.workspaceID)
    }

    @Test(arguments: [
        TaskSource.cli, .agent(sessionID: "s1"), .quickEntry, .recovered, .adopted,
        .remoteDevice(deviceID: UUID(uuidString: "66666666-6666-6666-6666-666666666666")!),
    ])
    func sourceRoundTripsThroughJSON(source: TaskSource) throws {
        let data = try JSONEncoder().encode(source)
        #expect(try JSONDecoder().decode(TaskSource.self, from: data) == source)
    }

    /// Builds before a source kind existed read it as `.cli` and keep the
    /// record, so a newer kind such as `remoteDevice` is safe to write.
    @Test func aSourceKindFromANewerBuildReadsAsCLI() throws {
        let newer = Data(#"{"kind":"carrierPigeon","deviceID":"66666666-6666-6666-6666-666666666666"}"#.utf8)
        #expect(try JSONDecoder().decode(TaskSource.self, from: newer) == .cli)
    }

    @Test
    func moveIntoAWorktreeRoundTripsAndOlderRecordsStillRead() throws {
        var record = TaskRecord(
            createdAt: Date(timeIntervalSince1970: 1_000),
            text: "Fix it",
            title: "Fix it",
            slug: "fix-it",
            source: .cli,
            setup: .started,
            parentTaskID: UUID(),
            startWork: TaskStartWork(
                branchPrefix: "fix",
                base: "main",
                source: .init(sessionID: "s1", panelID: UUID(), agent: "claude"),
                requestedAt: Date(timeIntervalSince1970: 1_500),
                state: .failed(reason: "hook failed")
            )
        )
        record.operation.base = .init(sha: "abc", ref: "origin/main", fetched: false, note: "offline")
        record.operation.worktree = .init(path: "/w", branch: "fix/fix-it", checkoutRoot: "/repo", added: false)
        record.operation.worktreeSession = .init(workspaceID: UUID(), panelID: UUID(), sessionID: "s2", forked: true)
        record.operation.sourceOutcome = .kept(reason: "typed")
        // A wait outside Toastty, with its wake to come, survives a relaunch.
        record.waiting = TaskWaiting(
            on: "email replies", since: Date(timeIntervalSince1970: 2_000), wakeAt: Date(timeIntervalSince1970: 3_000)
        )
        #expect(try JSONDecoder().decode(TaskRecord.self, from: JSONEncoder().encode(record)) == record)
        // Reserved but not added yet: not the task's worktree.
        #expect(record.worktree == nil)
        #expect(record.currentSessionID == "s2")

        // A record saved before tasks could move has none of these fields.
        var old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(TaskRecord(
            createdAt: Date(), text: "a", title: "a", slug: "a", source: .cli
        ))) as? [String: Any])
        old.removeValue(forKey: "startWork")
        old.removeValue(forKey: "parentTaskID")
        old["operation"] = [String: Any]()
        let decoded = try JSONDecoder().decode(TaskRecord.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(decoded.startWork == nil)
        #expect(decoded.operation == TaskOperation())
        #expect(decoded.waiting == nil)
    }

    /// An older build knows no `setAside` kind and would drop the whole
    /// task, so a set-aside move is saved as a failed one that says so.
    @Test func aMoveSetAsideRoundTripsAndReadsAsFailedWithoutItsMark() throws {
        var work = TaskStartWork(branchPrefix: "fix", requestedAt: Date(timeIntervalSince1970: 1_500))
        work.state = .setAside(reason: "fork failed")
        work.stoppedAt = Date(timeIntervalSince1970: 1_600)
        let data = try JSONEncoder().encode(work)
        #expect(try JSONDecoder().decode(TaskStartWork.self, from: data) == work)

        var older = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var state = try #require(older["state"] as? [String: Any])
        #expect(state["kind"] as? String == "failed")
        state.removeValue(forKey: "setAside")
        older["state"] = state
        let failed = try JSONDecoder().decode(TaskStartWork.self, from: JSONSerialization.data(withJSONObject: older))
        #expect(failed.state == .failed(reason: "fork failed"))
    }

    @Test
    func branchPrefixIsLowercaseWordsJoinedBySlashes() {
        for valid in ["fix", "feat", "user/vishal", "release-2"] {
            #expect(TaskStartWork.isValidBranchPrefix(valid), "\(valid)")
        }
        for invalid in ["", "Fix", "fix/", "/fix", "fix//x", "fix it", "-fix", "fix..x", String(repeating: "a", count: 41)] {
            #expect(TaskStartWork.isValidBranchPrefix(invalid) == false, "\(invalid)")
        }
    }

    /// Each state of a Merge's prompt has an exit, and only the waiting
    /// state takes the events that end it.
    @Test
    func aMergePromptWaitMovesOnlyThroughItsTransitions() {
        let at = Date(timeIntervalSince1970: 1_000)
        let later = at.addingTimeInterval(9)
        var record = TaskRecord(createdAt: at, text: "Fix", title: "Fix", slug: "fix", source: .cli)
        record.mergeFailure = TaskMergeFailure(at: at, reason: "old", cause: .refused)
        func applying(_ event: TaskMergePromptEvent, to start: TaskRecord) -> (applied: Bool, record: TaskRecord) {
            var copy = start
            let applied = copy.apply(event)
            return (applied, copy)
        }
        // Nothing waits, so nothing but a request applies.
        for event in [TaskMergePromptEvent.held(.agentWorking, typedAt: nil), .delivered(at: at),
                      .notDelivered(at: at, reason: "x"), .cancelled(at: at), .dropped] {
            let result = applying(event, to: record)
            #expect(result.applied == false, "\(event)")
            #expect(result.record == record)
        }
        let requested = applying(.requested(at: at, hold: nil, typedAt: nil), to: record)
        #expect(requested.applied)
        #expect(requested.record.mergeRequestedAt == at)
        #expect(requested.record.mergeFailure == nil)
        // A second request while one waits is refused; the caller drops the first.
        #expect(applying(.requested(at: later, hold: nil, typedAt: nil), to: requested.record).applied == false)

        let typedAt = at.addingTimeInterval(-5)
        let held = applying(.held(.possibleDraft, typedAt: typedAt), to: requested.record)
        #expect(held.applied)
        #expect(held.record.mergePromptWait == TaskMergePromptWait(since: at, hold: .possibleDraft, typedAt: typedAt))
        let waiting = held.record

        let delivered = applying(.delivered(at: later), to: waiting)
        #expect(delivered.applied)
        #expect(delivered.record.mergePromptWait == nil)
        #expect(delivered.record.mergeRequestedAt == later)

        let stopped = applying(.notDelivered(at: later, reason: "the agent is working on a turn"), to: waiting)
        #expect(stopped.applied)
        #expect(stopped.record.mergePromptWait == nil)
        #expect(stopped.record.mergeRequestedAt == nil)
        #expect(stopped.record.mergeFailure?.cause == .notDelivered)
        #expect(stopped.record.mergeFailure?.reason == "the agent is working on a turn")

        let cancelled = applying(.cancelled(at: later), to: waiting)
        #expect(cancelled.applied)
        #expect(cancelled.record.mergePromptWait == nil)
        #expect(cancelled.record.mergeRequestedAt == nil)
        #expect(cancelled.record.mergeCancelledAt == later)

        let dropped = applying(.dropped, to: waiting)
        #expect(dropped.applied)
        #expect(dropped.record.mergePromptWait == nil)
        #expect(dropped.record.mergeRequestedAt == nil)
        #expect(dropped.record.mergeFailure == nil)
    }

    @Test
    func aSavedMergePromptWaitLoadsAndAnOlderRecordHasNone() throws {
        var record = TaskRecord(createdAt: Date(timeIntervalSince1970: 1_000), text: "Fix", title: "Fix", slug: "fix", source: .cli)
        record.apply(.requested(at: Date(timeIntervalSince1970: 1_000), hold: .possibleDraft,
                                typedAt: Date(timeIntervalSince1970: 990)))
        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(TaskRecord.self, from: data)
        #expect(decoded == record)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        var object = try #require(json)
        object["mergePromptWait"] = nil
        let older = try JSONDecoder().decode(TaskRecord.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(older.mergePromptWait == nil)
    }
}
