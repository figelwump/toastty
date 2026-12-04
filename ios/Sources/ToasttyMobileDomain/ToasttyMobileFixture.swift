import Foundation
import RemoteProtocol

public enum ToasttyMobileFixture {
    public static let previewWorkspaceID = UUID(uuidString: "A1000000-0000-0000-0000-000000000001")!
    public static let panelOnlyWorkspaceID = UUID(uuidString: "A1000000-0000-0000-0000-000000000004")!
    public static let needsApprovalSubspaceID = UUID(uuidString: "A1000000-0000-0000-0000-000000000011")!
    public static let readySubspaceID = UUID(uuidString: "A1000000-0000-0000-0000-000000000012")!
    public static let workingSubspaceID = UUID(uuidString: "A1000000-0000-0000-0000-000000000013")!
    public static let doneSubspaceID = UUID(uuidString: "A1000000-0000-0000-0000-000000000014")!
    public static let scratchpadPanelID = UUID(uuidString: "C1000000-0000-0000-0000-000000000001")!
    public static let scratchpadConversationID = UUID(uuidString: "B1000000-0000-0000-0000-000000000007")!
    public static let documentPanelID = UUID(uuidString: "C1000000-0000-0000-0000-000000000002")!
    public static let htmlPanelID = UUID(uuidString: "C1000000-0000-0000-0000-000000000003")!
    public static let websitePanelID = UUID(uuidString: "C1000000-0000-0000-0000-000000000004")!
    public static let navigationScratchpadPanelID = UUID(uuidString: "C1000000-0000-0000-0000-000000000005")!

    public static let olderDocumentPanelID = UUID(uuidString: "C1000000-0000-0000-0000-000000000006")!
    public static let undatedDocumentPanelID = UUID(uuidString: "C1000000-0000-0000-0000-000000000007")!
    public static let smokeReportPanelID = UUID(uuidString: "C1000000-0000-0000-0000-000000000008")!
    public static let remoteReportPanelID = UUID(uuidString: "C1000000-0000-0000-0000-000000000009")!

    /// Fixed identities let UI fixtures exercise the same selection across reloads.
    public static let previewPanels: [RemoteWorkspacePanel] = [
        previewPanel(1, panelID: scratchpadPanelID, kind: "scratchpad", title: "Workspace map", revision: 1,
                     updatedAt: Date().addingTimeInterval(-120),
                     associatedConversationID: RemoteConversationID(rawValue: scratchpadConversationID)),
        previewPanel(2, panelID: documentPanelID, kind: "localDocument", title: "mobile-preview.md",
                     filePath: "/fixtures/toastty/docs/mobile-preview.md", updatedAt: Date().addingTimeInterval(-300)),
        previewPanel(3, panelID: htmlPanelID, kind: "browser", title: "preview.html",
                     url: URL(fileURLWithPath: "/fixtures/toastty/site/preview.html"), updatedAt: Date().addingTimeInterval(-3600)),
        previewPanel(4, panelID: websitePanelID, kind: "browser", title: "Example website",
                     tabNumber: 2, tabTitle: "Research", url: URL(string: "https://example.com"), updatedAt: Date().addingTimeInterval(-7200)),
        previewPanel(6, panelID: olderDocumentPanelID, kind: "localDocument", title: "Earlier notes",
                     updatedAt: Date().addingTimeInterval(-172800)),
        previewPanel(7, panelID: undatedDocumentPanelID, kind: "localDocument", title: "Undated notes"),
    ]

    public static let home: MobileHomeSnapshot = {
        let toasttyID = previewWorkspaceID
        let researchID = UUID(uuidString: "A1000000-0000-0000-0000-000000000002")!
        let releaseID = UUID(uuidString: "A1000000-0000-0000-0000-000000000003")!

        let toastty = MobileWorkspace(
            id: toasttyID,
            title: "toastty",
            conversations: [
                conversation(
                    1, workspaceID: toasttyID, workspaceTitle: "toastty",
                    cwd: "~/GiantThings/repos/toastty", agent: .claude,
                    title: "Mobile gateway design", status: .needsApproval,
                    availability: .pendingInteraction(preview: "Review the gateway command on the Mac"),
                    age: "2m", last: "Allow Toastty to run the focused iOS tests?",
                    executionProfile: RemoteSessionExecutionProfile(
                        modelIdentifier: "claude-opus-long-provider-model-identifier-for-accessibility-layout",
                        reasoningEffort: "high"
                    )
                ),
                conversation(
                    2, workspaceID: toasttyID, workspaceTitle: "toastty",
                    cwd: "~/GiantThings/repos/toastty-ios", agent: .codex,
                    title: "Sparkle updater fix", status: .working,
                    availability: .unavailable(reason: "working"),
                    age: "now", last: "Running the remote iOS test suite",
                    turnElapsedSeconds: 221, lastTurnDuration: 125
                ),
                conversation(
                    3, workspaceID: toasttyID, workspaceTitle: "toastty",
                    cwd: nil, agent: .claude,
                    title: "Panel focus bug", status: .ready,
                    availability: .unavailable(reason: "prompt not open"),
                    age: "18m", last: "Fixed panel focus and verified keyboard navigation",
                    isFlaggedForLater: true, lastTurnDuration: 754
                ),
                conversation(
                    4, workspaceID: toasttyID, workspaceTitle: "toastty",
                    cwd: "~/GiantThings/repos/toastty", agent: .codex,
                    title: "Release notes draft", status: .error,
                    availability: .unavailable(reason: "prompt not open"),
                    age: "1h", last: "Release note generation failed: missing metadata"
                ),
            ],
            panels: previewPanels,
            // Enough chips to wrap the home header, including one past the
            // 160pt chip cap.
            annotations: [
                RemoteWorkspaceAnnotation(key: "build", text: "build 0.8.3-35", color: "#B7AEA5"),
                RemoteWorkspaceAnnotation(
                    key: "git-branch", text: "feat/ios-workspace-annotations-and-chip-colors", color: "#7AA2F7"
                ),
                RemoteWorkspaceAnnotation(
                    key: "github-pr", text: "PR #12",
                    url: URL(string: "https://github.com/example/toastty/pull/12"), color: "#5BA08A"
                ),
                RemoteWorkspaceAnnotation(key: "review", text: "review: 2 open", color: "#E8A635"),
                RemoteWorkspaceAnnotation(key: "task-status", text: "Working", color: "#A78BFA"),
            ]
        )

        let research = MobileWorkspace(
            id: researchID,
            title: "herdr research",
            conversations: [
                conversation(
                    5, workspaceID: researchID, workspaceTitle: "herdr research",
                    cwd: "~/GiantThings/playground/herdr", agent: .claude,
                    title: "Architecture review", status: .working,
                    availability: .unavailable(reason: "working"),
                    age: "now", last: "Launched two reviewers; will merge their findings",
                    // Waiting: its own turn ended, so it has no running turn.
                    waiting: MobileWaitingSummary(
                        summary: SessionWaitingSummary(items: [
                            .init(id: "agent-1", kind: .agent, label: "reviewer", detail: "Check tests for the race"),
                            .init(id: "agent-2", kind: .agent, label: "Explore", detail: "Find unread callers"),
                            .init(id: "shell-1", kind: .process, label: "shell", detail: "npm test -- unread"),
                        ]),
                        elapsedByItemID: [
                            "agent-1": MobileActivityAge(secondsAtReceipt: 160, receivedAtMonotonicTime: fixtureReceiptTime),
                            "agent-2": MobileActivityAge(secondsAtReceipt: 65, receivedAtMonotonicTime: fixtureReceiptTime),
                        ]
                    )
                ),
                conversation(
                    6, workspaceID: researchID, workspaceTitle: "herdr research",
                    cwd: nil, agent: .claude,
                    title: "Log spelunking", status: .idle,
                    availability: .unavailable(reason: "offline"),
                    age: "2d", last: "Conversation readable — resume on desktop"
                ),
            ]
        )

        let release = MobileWorkspace(
            id: releaseID,
            title: "release 0.9.0",
            conversations: [
                conversation(
                    7, workspaceID: releaseID, workspaceTitle: "release 0.9.0",
                    cwd: "~/…/toastty-worktrees/release", agent: .codex,
                    title: "Changelog + tag", status: .ready,
                    availability: .openPrompt,
                    age: "9m", last: "Which build number should I use?",
                    executionProfile: RemoteSessionExecutionProfile(
                        modelIdentifier: "gpt-6", reasoningEffort: "xhigh"
                    )
                ),
                conversation(
                    8, workspaceID: releaseID, workspaceTitle: "release 0.9.0",
                    cwd: "~/…/toastty-worktrees/release-notes", agent: .claude,
                    title: "Smoke test triage", status: .ready,
                    availability: .localDraft,
                    age: "3h", last: "A desktop draft is in progress"
                ),
            ],
            annotations: [
                RemoteWorkspaceAnnotation(
                    key: "ci", text: "CI failing",
                    url: URL(string: "https://github.com/example/toastty/actions"), color: "#E55C5C"
                ),
                RemoteWorkspaceAnnotation(key: "deploy", text: "canary 20%", color: "#E8A635"),
                // A dark custom color, and a link only the Mac can reach.
                RemoteWorkspaceAnnotation(
                    key: "preview", text: "localhost:8080",
                    url: URL(string: "http://localhost:8080"), color: "#3B2A6E"
                ),
            ]
        )

        let panelOnly = MobileWorkspace(
            id: panelOnlyWorkspaceID,
            title: "Preview playground",
            conversations: [],
            panels: [
                previewPanel(5, panelID: navigationScratchpadPanelID, kind: "scratchpad",
                             title: "Navigation sketch", tabNumber: 3, tabTitle: "Navigation", revision: 1),
                // Same-titled reports from two runs, told apart by folder.
                previewPanel(8, panelID: smokeReportPanelID, kind: "localDocument", title: "report.json",
                             tabNumber: 3, tabTitle: "Navigation",
                             filePath: "/fixtures/playground/artifacts/smoke/report.json"),
                previewPanel(9, panelID: remoteReportPanelID, kind: "localDocument", title: "report.json",
                             tabNumber: 3, tabTitle: "Navigation",
                             filePath: "/fixtures/playground/artifacts/remote/report.json"),
            ]
        )

        return MobileHomeSnapshot(
            hostName: "mac-studio",
            workspaces: [toastty, research, release, panelOnly] + subspaces(of: toasttyID)
        )
    }()

    public static let coordinatorWorkspaceID = UUID(uuidString: "A1000000-0000-0000-0000-000000000090")!
    public static let coordinatorConversationID = UUID(uuidString: "B1000000-0000-0000-0000-000000000090")!
    public static let coordinatorScratchpadPanelID = UUID(uuidString: "C1000000-0000-0000-0000-000000000090")!
    /// The Mac's Open Policy shows the policy as a panel in the coordinator's
    /// workspace. The tab's … menu lists Policy once, not this panel too.
    public static let coordinatorPolicyPanelID = UUID(uuidString: "C1000000-0000-0000-0000-000000000091")!

    /// `snapshot` with the Mac's coordinator workspace. Its session has
    /// `status`; without one the workspace lists no session, as while the
    /// coordinator does not run or is starting. The coordinator's session
    /// asks for approval and waits in Needs you, so a test can check that
    /// Home leaves it out.
    public static func withCoordinator(
        _ snapshot: MobileHomeSnapshot,
        status: RemoteSessionPresentationStatus?,
        chatRead: RemoteCoordinatorChatReadPoint? = nil
    ) -> MobileHomeSnapshot {
        let conversations = status.map { status in
            [MobileConversation(
                id: coordinatorConversationID,
                workspaceID: coordinatorWorkspaceID,
                workspaceTitle: "Coordinator",
                cwd: "~/.toastty/coordinator",
                agent: .claude,
                title: "Toasty",
                state: .known(status),
                inputAvailability: status == .working ? .unavailable(reason: "Claude is working") : .openPrompt,
                age: "1m",
                activityAge: MobileActivityAge(secondsAtReceipt: 60, receivedAtMonotonicTime: fixtureReceiptTime),
                lastActivity: "Two tasks moved."
            )]
        } ?? []
        let coordinator = MobileWorkspace(
            id: coordinatorWorkspaceID,
            title: "Coordinator",
            conversations: conversations,
            panels: [
                previewPanel(90, panelID: coordinatorScratchpadPanelID, kind: "scratchpad", title: "Release plan",
                             tabNumber: 90, tabTitle: "Coordinator", revision: 1),
                previewPanel(91, panelID: coordinatorPolicyPanelID, kind: "localDocument", title: "policy.md",
                             tabNumber: 90, tabTitle: "Coordinator",
                             filePath: "/fixtures/home/.toastty/coordinator/policy.md"),
            ],
            isCoordinator: true,
            coordinatorConversationID: status == nil ? nil : coordinatorConversationID,
            coordinatorChatRead: chatRead
        )
        return MobileHomeSnapshot(
            hostName: snapshot.hostName,
            workspaces: [coordinator] + snapshot.workspaces,
            taskBoard: snapshot.taskBoard
        )
    }

    public static let questionTaskID = UUID(uuidString: "D1000000-0000-0000-0000-000000000001")!
    /// The ID of early-session-titles' open question, which the fixture
    /// chat's question card answers.
    public static let questionRequestID = UUID(uuidString: "D1000000-0000-0000-0000-0000000000A1")!
    /// An earlier question of early-session-titles, which the user
    /// answered in the task.
    public static let earlierQuestionRequestID = UUID(uuidString: "D1000000-0000-0000-0000-0000000000A2")!
    public static let reviewTaskID = UUID(uuidString: "D1000000-0000-0000-0000-000000000002")!
    public static let setupFailedTaskID = UUID(uuidString: "D1000000-0000-0000-0000-000000000003")!
    public static let startingTaskID = UUID(uuidString: "D1000000-0000-0000-0000-000000000004")!
    public static let shippedTaskID = UUID(uuidString: "D1000000-0000-0000-0000-000000000005")!
    public static let otherProjectTaskID = UUID(uuidString: "D1000000-0000-0000-0000-000000000012")!
    public static let shareSheetTaskID = UUID(uuidString: "D1000000-0000-0000-0000-000000000016")!
    public static let steerChipTaskID = UUID(uuidString: "D1000000-0000-0000-0000-000000000017")!
    public static let finishedDoneTaskID = UUID(uuidString: "D1000000-0000-0000-0000-000000000030")!
    public static let finishedArchivedTaskID = UUID(uuidString: "D1000000-0000-0000-0000-000000000031")!

    public static let finishedOlderDoneTaskID = UUID(uuidString: "D1000000-0000-0000-0000-000000000032")!

    public static let releaseTaskID = UUID(uuidString: "D1000000-0000-0000-0000-000000000033")!

    private static func taskScratchpad(_ number: Int, _ title: String) -> RemoteTaskScratchpad {
        RemoteTaskScratchpad(
            documentID: UUID(uuidString: String(format: "D4000000-0000-0000-0000-%012d", number))!, title: title
        )
    }

    /// The Scratchpads of the review task, the newest first: one more than
    /// a card shows before its "+1 more".
    public static let reviewTaskScratchpads = [
        taskScratchpad(1, "Verification report"),
        taskScratchpad(2, "Rows at four sidebar widths, with a long title that a narrow card has to cut"),
        taskScratchpad(3, "Row heights"),
        removedTaskScratchpad,
    ]
    /// The fixture Mac no longer has this Scratchpad's document.
    public static let removedTaskScratchpad = taskScratchpad(4, "First sketch")
    public static let questionTaskScratchpads = [taskScratchpad(5, "Badge count: options")]
    public static let releaseTaskScratchpads = [taskScratchpad(6, "Release checks")]

    /// A release task that finished last month and reported its tags: the
    /// coordinator's released card names it. Only the fixture that shows
    /// that card shares it, so the other fixture chats' lists stay as they
    /// are.
    public static let releaseFinishedTask = RemoteFinishedTask(
        id: releaseTaskID, title: "Release toastty 0.10.1", group: .done, stageTitle: "Done",
        stageReason: "marked done", statusLine: "Done", projectTitle: "toastty",
        doneAt: Date().addingTimeInterval(-31 * 24 * 60 * 60),
        release: RemoteTaskRelease(tags: ["v0.10.1", "ios-v0.1.0"]),
        scratchpads: releaseTaskScratchpads
    )

    /// The fixture Mac's recent finished tasks, which leave its task board:
    /// a Done task whose task space closed two days ago, with its merged
    /// pull request; an archived one, which finished yesterday; and a Done
    /// task that finished a month ago. The fixture chats link the first two.
    /// The mention list shows only the first before a search.
    public static let finishedTasks: RemoteFinishedTasks = {
        let day: TimeInterval = 24 * 60 * 60
        let now = Date()
        return RemoteFinishedTasks(
            revision: "f1n15hed0000c0de",
            tasks: [
                RemoteFinishedTask(
                    id: finishedArchivedTaskID, title: "csv-export-spike", group: .archived, stageTitle: "Archived",
                    stageReason: "closed without finishing", statusLine: "Archived", projectTitle: "toastty",
                    doneAt: now.addingTimeInterval(-day)
                ),
                RemoteFinishedTask(
                    id: finishedDoneTaskID, title: "signup-feedback-form", group: .done, stageTitle: "Done",
                    stageReason: "merged", statusLine: "Done", projectTitle: "toastty",
                    pullRequest: RemoteTaskPullRequest(
                        number: 212, url: URL(string: "https://github.com/example/toastty/pull/212")!, state: .merged
                    ),
                    doneAt: now.addingTimeInterval(-2 * day)
                ),
                RemoteFinishedTask(
                    id: finishedOlderDoneTaskID, title: "onboarding-copy-pass", group: .done, stageTitle: "Done",
                    stageReason: "merged", statusLine: "Done", projectTitle: "toastty",
                    pullRequest: RemoteTaskPullRequest(
                        number: 158, url: URL(string: "https://github.com/example/toastty/pull/158")!, state: .merged
                    ),
                    doneAt: now.addingTimeInterval(-30 * day)
                ),
            ]
        )
    }()

    /// `home` from a Mac with the task system on. Its task spaces are
    /// tasks: compact-session-rows waits for approval, early-session-titles
    /// asks a question, ios-subspaces is working, and sidebar-done-subspaces
    /// is done. A review task holds PR #36; one task's setup failed; the
    /// question task started two tasks: one starts, and one merged and waits
    /// for a release. One task's project is not open.
    /// The emptyos project holds one task space for each other Merge
    /// control state; see `taskActionTasks`.
    public static let taskHome: MobileHomeSnapshot = {
        let toasttyID = previewWorkspaceID
        let now = Date()
        func pullRequest(_ number: Int, _ state: RemoteTaskPullRequestState) -> RemoteTaskPullRequest {
            RemoteTaskPullRequest(
                number: number, url: URL(string: "https://github.com/example/toastty/pull/\(number)")!, state: state
            )
        }
        let board = RemoteTaskBoard(
            tasks: [
                RemoteTaskSummary(
                    id: questionTaskID, title: "early-session-titles", group: .needsYou, mark: .question,
                    statusLine: "Asks: Should the badge count tasks or sessions?",
                    rowSummary: "Asks: Should the badge count tasks or sessions?",
                    stageTitle: "Needs you", stageReason: "the agent asked a question",
                    projectWorkspaceID: toasttyID, projectTitle: "toastty",
                    taskSpaceWorkspaceID: readySubspaceID, pullRequest: pullRequest(45, .open), activityAt: now,
                    // GitHub reports a blocker, so the control opens the PR.
                    mergeControl: RemoteTaskMergeControl(
                        kind: .openPullRequest, title: "Open PR #45", detail: "Checks failing",
                        menu: [RemoteTaskActionItem(action: .merge, title: "Merge PR #45"), archiveTaskItem]
                    ),
                    actions: [mergeItem, archiveItem],
                    childProgress: RemoteTaskChildProgress(merged: 1, total: 2),
                    attention: .awaitingReply,
                    question: RemoteTaskQuestion(id: questionRequestID, text: "Should the badge count tasks or sessions?"),
                    questionAnswers: [RemoteTaskQuestionAnswer(requestID: earlierQuestionRequestID, outcome: .inTask)],
                    scratchpads: questionTaskScratchpads
                ),
                RemoteTaskSummary(
                    id: startingTaskID, title: "Split the parser", group: .running, mark: .starting,
                    statusLine: "Moving to worktree · fetching base", rowSummary: "Moving to worktree · fetching base",
                    stageTitle: "Starting", stageReason: "Moving to worktree · fetching base",
                    projectWorkspaceID: toasttyID, projectTitle: "toastty", activityAt: now,
                    actions: [deleteItem],
                    parentTaskID: questionTaskID, parentTaskTitle: "early-session-titles"
                ),
                RemoteTaskSummary(
                    id: reviewTaskID, title: "compact-session-rows", group: .needsYou,
                    statusLine: "Claude is waiting for your input",
                    stageTitle: "Needs you", stageReason: "the agent asked for input",
                    projectWorkspaceID: toasttyID, projectTitle: "toastty",
                    taskSpaceWorkspaceID: needsApprovalSubspaceID, pullRequest: pullRequest(36, .open),
                    activityAt: now,
                    mergeControl: mergeControl(pullRequest: 36),
                    actions: [mergeItem, archiveItem],
                    attention: .agentNeedsInput,
                    scratchpads: reviewTaskScratchpads
                ),
                RemoteTaskSummary(
                    id: setupFailedTaskID, title: "Composer blank line", group: .needsYou,
                    statusLine: "⚠ setup failed", rowSummary: "⚠ setup failed",
                    stageTitle: "Needs you", stageReason: "create_hook exited 1: tuist install failed",
                    projectWorkspaceID: toasttyID, projectTitle: "toastty", activityAt: now,
                    actions: [RemoteTaskActionItem(action: .retry, title: "Retry Setup"), deleteItem],
                    attention: .setupFailed
                ),
                RemoteTaskSummary(
                    id: workingSubspaceID, hasRecord: false, title: "ios-subspaces", group: .running,
                    statusLine: "Claude · working", stageTitle: "Running", stageReason: "Claude · working",
                    projectWorkspaceID: toasttyID, projectTitle: "toastty",
                    taskSpaceWorkspaceID: workingSubspaceID, activityAt: now
                ),
                RemoteTaskSummary(
                    id: doneSubspaceID, hasRecord: false, title: "sidebar-done-subspaces", group: .done, mark: .done,
                    statusLine: "Done", stageTitle: "Done", stageReason: "marked done",
                    projectWorkspaceID: toasttyID, projectTitle: "toastty",
                    taskSpaceWorkspaceID: doneSubspaceID, activityAt: now
                ),
                RemoteTaskSummary(
                    id: shippedTaskID, title: "Parent task rollup", group: .toShip, mark: .toShip,
                    statusLine: "Merged · waiting for a release", stageTitle: "To ship",
                    stageReason: "merged, waiting for a release tag",
                    projectWorkspaceID: toasttyID, projectTitle: "toastty",
                    pullRequest: pullRequest(259, .merged), activityAt: now,
                    parentTaskID: questionTaskID, parentTaskTitle: "early-session-titles"
                ),
                // Two more merged tasks wait for the same release.
                RemoteTaskSummary(
                    id: shareSheetTaskID, title: "Share sheet links", group: .toShip, mark: .toShip,
                    statusLine: "Merged · waiting for a release", stageTitle: "To ship",
                    stageReason: "merged, waiting for a release tag",
                    projectWorkspaceID: toasttyID, projectTitle: "toastty",
                    pullRequest: pullRequest(330, .merged), activityAt: now.addingTimeInterval(-2 * 3600)
                ),
                RemoteTaskSummary(
                    id: steerChipTaskID, title: "Steer chip fix", group: .toShip, mark: .toShip,
                    statusLine: "Merged · waiting for a release", stageTitle: "To ship",
                    stageReason: "merged, waiting for a release tag",
                    projectWorkspaceID: toasttyID, projectTitle: "toastty",
                    pullRequest: pullRequest(327, .merged), activityAt: now.addingTimeInterval(-26 * 3600)
                ),
                // Its project is not open on the Mac, so Home lists it in
                // the Other tasks card.
                RemoteTaskSummary(
                    id: otherProjectTaskID, title: "Linux port spike", group: .idle,
                    statusLine: "Codex · idle", rowSummary: "Codex · idle",
                    stageTitle: "Idle", stageReason: "Codex · idle",
                    projectTitle: "linux-port", activityAt: now,
                    actions: [markDoneItem, archiveItem]
                ),
            ] + taskActionTasks(now: now),
            needsYou: [
                RemoteTaskBoardEntry(taskID: questionTaskID),
                RemoteTaskBoardEntry(taskID: startingTaskID, isLinkedChild: true, isContext: true),
                RemoteTaskBoardEntry(taskID: reviewTaskID),
                RemoteTaskBoardEntry(taskID: setupFailedTaskID),
                RemoteTaskBoardEntry(taskID: completeTaskID),
                RemoteTaskBoardEntry(taskID: cleanupStoppedTaskID),
            ],
            running: [RemoteTaskBoardEntry(taskID: workingSubspaceID), RemoteTaskBoardEntry(taskID: mergingTaskID)],
            idle: [RemoteTaskBoardEntry(taskID: archiveTaskID), RemoteTaskBoardEntry(taskID: otherProjectTaskID)],
            toShip: [RemoteTaskShipLane(
                id: "toastty", projectTitle: "toastty", count: 3,
                recentTaskIDs: [shippedTaskID, shareSheetTaskID, steerChipTaskID],
                taskIDs: [shippedTaskID, shareSheetTaskID, steerChipTaskID]
            )],
            doneCount: 14,
            finishedByProject: [
                RemoteTaskProjectTally(projectWorkspaceID: toasttyID, toShipCount: 3, doneCount: 12),
                RemoteTaskProjectTally(projectWorkspaceID: emptyosWorkspaceID, toShipCount: 0, doneCount: 2),
            ]
        )
        return MobileHomeSnapshot(
            hostName: home.hostName,
            workspaces: home.workspaces + taskActionWorkspaces(),
            taskBoard: MobileTaskBoard(board)
        )
    }()

    /// `taskHome` while a production service is down: the question task
    /// has the production-down mark, so Home and the Coordinator tab list it
    /// first, in red.
    public static let criticalTaskHome: MobileHomeSnapshot = {
        var board = taskHome.taskBoard!.source
        board.tasks = board.tasks.map { task in
            guard task.id == questionTaskID else { return task }
            var critical = task
            critical.critical = TaskCritical(
                reason: .productionDown, service: "api.example.com", since: Date().addingTimeInterval(-28 * 60)
            )
            return critical
        }
        return MobileHomeSnapshot(hostName: taskHome.hostName, workspaces: taskHome.workspaces, taskBoard: MobileTaskBoard(board))
    }()

    /// A Mac with the task system on where nothing needs the user: one
    /// session works, one task runs and one is idle. Home's Needs you
    /// segment shows its empty state.
    public static let quietTaskHome = makeQuietTaskHome(needsYou: [])

    public static let pickWorkspaceTaskID = UUID(uuidString: "D1000000-0000-0000-0000-000000000020")!

    /// A task waiting for a workspace, with Delete and instructions to
    /// choose its workspace on the Mac.
    public static let pickWorkspaceTaskHome = makeQuietTaskHome(needsYou: [
        RemoteTaskSummary(
            id: pickWorkspaceTaskID, title: "Fix the settings typo", group: .needsYou,
            statusLine: "⚠ pick a workspace", rowSummary: "⚠ pick a workspace",
            stageTitle: "Needs you", stageReason: "No workspace was named. Pick a workspace for this task.",
            activityAt: Date(),
            actions: [RemoteTaskActionItem(action: .delete, title: "Delete Task")],
            macStep: "Pick the workspace on your Mac: open Tasks with ⌘⇧T, select this task, and choose a workspace."
        ),
    ])

    private static func makeQuietTaskHome(needsYou: [RemoteTaskSummary]) -> MobileHomeSnapshot {
        let toasttyID = previewWorkspaceID
        let now = Date()
        let toastty = MobileWorkspace(
            id: toasttyID,
            title: "toastty",
            conversations: [
                conversation(
                    2, workspaceID: toasttyID, workspaceTitle: "toastty",
                    cwd: "~/GiantThings/repos/toastty", agent: .codex,
                    title: "Sparkle update check", status: .working,
                    availability: .unavailable(reason: "working"), age: "now", last: "Running the test suite"
                ),
            ]
        )
        func task(_ id: UUID, _ title: String, _ group: RemoteTaskGroup, _ status: String) -> RemoteTaskSummary {
            RemoteTaskSummary(
                id: id, title: title, group: group, statusLine: status,
                stageTitle: group == .running ? "Running" : "Idle", stageReason: status,
                projectWorkspaceID: toasttyID, projectTitle: "toastty", activityAt: now
            )
        }
        let board = RemoteTaskBoard(
            tasks: needsYou + [
                task(startingTaskID, "Split the parser", .running, "Claude · working"),
                task(otherProjectTaskID, "Linux port spike", .idle, "Codex · idle"),
            ],
            needsYou: needsYou.map { RemoteTaskBoardEntry(taskID: $0.id) },
            running: [RemoteTaskBoardEntry(taskID: startingTaskID)],
            idle: [RemoteTaskBoardEntry(taskID: otherProjectTaskID)],
            doneCount: 3
        )
        return MobileHomeSnapshot(hostName: home.hostName, workspaces: [toastty], taskBoard: MobileTaskBoard(board))
    }

    public static let longNamesWorkspaceID = UUID(uuidString: "A3000000-0000-0000-0000-000000000001")!
    public static let longNamesQuestionSubspaceID = UUID(uuidString: "A3000000-0000-0000-0000-000000000011")!
    public static let longNamesQuestionTaskID = UUID(uuidString: "D3000000-0000-0000-0000-000000000001")!
    public static let longNamesStartingTaskID = UUID(uuidString: "D3000000-0000-0000-0000-000000000002")!
    public static let longNamesShippedTaskID = UUID(uuidString: "D3000000-0000-0000-0000-000000000003")!
    public static let longNamesOtherProjectTaskID = UUID(uuidString: "D3000000-0000-0000-0000-000000000004")!

    /// A Mac with the task system on whose project, tasks and sessions have
    /// long names, for rows that must keep their text on the screen: a
    /// question task space with a pull request and child progress, a
    /// starting task with child progress, a merged task that waits for a
    /// release, and a question in a project that is not open.
    public static let longNamesTaskHome: MobileHomeSnapshot = {
        let projectID = longNamesWorkspaceID
        let project = "toastty-ios-coordinator-parity-integration"
        let closedProject = "linux-port-with-a-long-name"
        let now = Date()
        func pullRequest(_ number: Int, _ state: RemoteTaskPullRequestState) -> RemoteTaskPullRequest {
            RemoteTaskPullRequest(
                number: number, url: URL(string: "https://github.com/example/toastty/pull/\(number)")!, state: state
            )
        }
        let question = "Asks: Should the app badge count sessions, tasks, or both, and should reviews count?"
        let workspaces = [
            MobileWorkspace(
                id: projectID,
                title: project,
                conversations: [
                    conversation(
                        31, workspaceID: projectID, workspaceTitle: project, cwd: "~/GiantThings/repos/toastty",
                        agent: .claude, title: "Investigate why the gateway drops the websocket after sleep",
                        status: .needsApproval, availability: .pendingInteraction(preview: "Review the command on the Mac"),
                        age: "2m", last: "Allow Toastty to run scripts/remote/test.sh --platform ios?"
                    ),
                ]
            ),
            MobileWorkspace(
                id: longNamesQuestionSubspaceID,
                title: "decide-the-badge-rule-for-reviews",
                conversations: [
                    conversation(
                        32, workspaceID: longNamesQuestionSubspaceID, workspaceTitle: "decide-the-badge-rule-for-reviews",
                        cwd: "~/GiantThings/repos/toastty-decide-the-badge-rule", agent: .claude, title: "",
                        status: .ready, availability: .unavailable(reason: "prompt not open"),
                        age: "12m", last: "Which badge rule do you want?"
                    ),
                ],
                annotations: [
                    RemoteWorkspaceAnnotation(
                        key: "github-pr", text: "PR #1188",
                        url: URL(string: "https://github.com/example/toastty/pull/1188"), color: "#5BA08A"
                    ),
                ],
                parentWorkspaceID: projectID
            ),
        ]
        let board = RemoteTaskBoard(
            tasks: [
                RemoteTaskSummary(
                    id: longNamesQuestionTaskID, title: "decide-the-badge-rule-for-reviews", group: .needsYou,
                    mark: .question, statusLine: question, rowSummary: question,
                    stageTitle: "Needs you", stageReason: "the agent asked a question",
                    projectWorkspaceID: projectID, projectTitle: project,
                    taskSpaceWorkspaceID: longNamesQuestionSubspaceID, pullRequest: pullRequest(1188, .open),
                    activityAt: now, childProgress: RemoteTaskChildProgress(merged: 2, total: 5)
                ),
                RemoteTaskSummary(
                    id: longNamesStartingTaskID, title: "Parent without merged children yet", group: .running,
                    mark: .starting, statusLine: "Moving to worktree · fetching base",
                    rowSummary: "Moving to worktree · fetching base",
                    stageTitle: "Starting", stageReason: "Moving to worktree · fetching base",
                    projectWorkspaceID: projectID, projectTitle: project, activityAt: now,
                    childProgress: RemoteTaskChildProgress(merged: 0, total: 3)
                ),
                RemoteTaskSummary(
                    id: longNamesShippedTaskID, title: "Shipped change with a longer title than most", group: .toShip,
                    mark: .toShip, statusLine: "Merged · waiting for a release", stageTitle: "To ship",
                    stageReason: "merged, waiting for a release tag",
                    projectWorkspaceID: projectID, projectTitle: project,
                    pullRequest: pullRequest(1204, .merged), activityAt: now
                ),
                RemoteTaskSummary(
                    id: longNamesOtherProjectTaskID, title: "Question in a closed project", group: .needsYou,
                    mark: .question, statusLine: "Asks: Which base branch should the port start from?",
                    rowSummary: "Asks: Which base branch should the port start from?",
                    stageTitle: "Needs you", stageReason: "the agent asked a question",
                    projectTitle: closedProject, activityAt: now
                ),
            ],
            needsYou: [
                RemoteTaskBoardEntry(taskID: longNamesQuestionTaskID),
                RemoteTaskBoardEntry(taskID: longNamesOtherProjectTaskID),
            ],
            running: [RemoteTaskBoardEntry(taskID: longNamesStartingTaskID)],
            toShip: [RemoteTaskShipLane(
                id: "long-names", projectTitle: project, count: 1,
                recentTaskIDs: [longNamesShippedTaskID], taskIDs: [longNamesShippedTaskID]
            )],
            doneCount: 104,
            finishedByProject: [RemoteTaskProjectTally(projectWorkspaceID: projectID, toShipCount: 1, doneCount: 104)]
        )
        return MobileHomeSnapshot(hostName: home.hostName, workspaces: workspaces, taskBoard: MobileTaskBoard(board))
    }()

    /// Task worktrees spawned from the toastty workspace, one in each state
    /// a subspace row shows. Three come from the first session and one from
    /// the second, so the ⑂ filter has something to leave out.
    private static func subspaces(of parentID: UUID) -> [MobileWorkspace] {
        let firstSpawner = UUID(uuidString: "B1000000-0000-0000-0000-000000000001")!
        let secondSpawner = UUID(uuidString: "B1000000-0000-0000-0000-000000000002")!
        func pullRequest(_ text: String, _ number: Int) -> RemoteWorkspaceAnnotation {
            RemoteWorkspaceAnnotation(
                key: "github-pr", text: text,
                url: URL(string: "https://github.com/example/toastty/pull/\(number)"), color: "#5BA08A"
            )
        }
        return [
            MobileWorkspace(
                id: needsApprovalSubspaceID,
                title: "compact-session-rows",
                conversations: [
                    conversation(
                        9, workspaceID: needsApprovalSubspaceID, workspaceTitle: "compact-session-rows",
                        cwd: "~/GiantThings/repos/toastty-compact-session-rows", agent: .claude,
                        title: "Implement compact rows", status: .needsApproval,
                        availability: .pendingInteraction(preview: "Review the push on the Mac"),
                        age: "5m", last: "Push feat/compact-session-rows?"
                    ),
                    conversation(
                        13, workspaceID: needsApprovalSubspaceID, workspaceTitle: "compact-session-rows",
                        cwd: "~/GiantThings/repos/toastty-compact-session-rows", agent: .codex,
                        title: "Second-opinion review", status: .idle,
                        availability: .unavailable(reason: "prompt not open"),
                        age: "40m", last: "Two findings, both addressed"
                    ),
                ],
                annotations: [pullRequest("PR #36", 36)],
                parentWorkspaceID: parentID,
                spawningConversationID: firstSpawner
            ),
            MobileWorkspace(
                id: readySubspaceID,
                title: "early-session-titles",
                conversations: [
                    conversation(
                        10, workspaceID: readySubspaceID, workspaceTitle: "early-session-titles",
                        cwd: "~/GiantThings/repos/toastty-early-session-titles", agent: .claude,
                        title: "", status: .ready,
                        availability: .unavailable(reason: "prompt not open"),
                        age: "25m", last: "CI green, PR ready for review"
                    ),
                ],
                // The primary annotation wins the row's one chip over the
                // pull request.
                annotations: [
                    pullRequest("PR #45", 45),
                    RemoteWorkspaceAnnotation(key: "ticket", text: "TOAST-45", color: "#7AA2F7"),
                ],
                parentWorkspaceID: parentID,
                spawningConversationID: firstSpawner,
                primaryAnnotationKey: "ticket"
            ),
            MobileWorkspace(
                id: workingSubspaceID,
                title: "ios-subspaces",
                conversations: [
                    conversation(
                        11, workspaceID: workingSubspaceID, workspaceTitle: "ios-subspaces",
                        cwd: "~/GiantThings/repos/toastty-ios-subspaces", agent: .claude,
                        title: "Port subspaces to iOS", status: .working,
                        availability: .unavailable(reason: "working"),
                        age: "now", last: "Editing ToasttyHomeView.swift"
                    ),
                ] + (14...18).map { number in
                    // Enough idle sessions that its page caps the list.
                    conversation(
                        number, workspaceID: workingSubspaceID, workspaceTitle: "ios-subspaces",
                        cwd: "~/GiantThings/repos/toastty-ios-subspaces", agent: .codex,
                        title: "Subspace follow-up \(number - 13)", status: .idle,
                        availability: .unavailable(reason: "prompt not open"),
                        age: "\(number - 12)h", last: "Done."
                    )
                },
                parentWorkspaceID: parentID,
                spawningConversationID: secondSpawner
            ),
            MobileWorkspace(
                id: doneSubspaceID,
                title: "sidebar-done-subspaces",
                conversations: [
                    // The unread turn that set the mark; the mark hides it.
                    conversation(
                        12, workspaceID: doneSubspaceID, workspaceTitle: "sidebar-done-subspaces",
                        cwd: "~/GiantThings/repos/toastty-sidebar-done-subspaces", agent: .claude,
                        title: "Mark subspaces done", status: .ready,
                        availability: .unavailable(reason: "prompt not open"),
                        age: "4h", last: "Auto-merge enabled"
                    ),
                ],
                annotations: [pullRequest("#40 merged", 40)],
                parentWorkspaceID: parentID,
                spawningConversationID: firstSpawner,
                isDone: true
            ),
        ]
    }

    private static func previewPanel(
        _ number: Int,
        panelID: UUID,
        kind: String,
        title: String,
        tabNumber: Int = 1,
        tabTitle: String = "iOS preview",
        revision: Int? = nil,
        filePath: String? = nil,
        url: URL? = nil,
        updatedAt: Date? = nil,
        associatedConversationID: RemoteConversationID? = nil
    ) -> RemoteWorkspacePanel {
        RemoteWorkspacePanel(
            panelID: panelID,
            auxiliaryTabID: UUID(uuidString: String(format: "D1000000-0000-0000-0000-%012d", number))!,
            workspaceTabID: UUID(uuidString: String(format: "E1000000-0000-0000-0000-%012d", tabNumber))!,
            workspaceTabTitle: tabTitle,
            kind: kind,
            title: title,
            revision: revision,
            filePath: filePath,
            url: url,
            updatedAt: updatedAt,
            associatedConversationID: associatedConversationID
        )
    }

    static func conversation(
        _ number: Int,
        workspaceID: UUID,
        workspaceTitle: String,
        cwd: String?,
        agent: AgentKind,
        title: String,
        status: RemoteSessionPresentationStatus,
        availability: MobileInputAvailability,
        age: String,
        last: String,
        executionProfile: RemoteSessionExecutionProfile? = nil,
        isFlaggedForLater: Bool = false,
        turnElapsedSeconds: Int? = nil,
        lastTurnDuration: TimeInterval? = nil,
        waiting: MobileWaitingSummary? = nil
    ) -> MobileConversation {
        MobileConversation(
            id: UUID(uuidString: String(format: "B1000000-0000-0000-0000-%012d", number))!,
            workspaceID: workspaceID,
            workspaceTitle: workspaceTitle,
            cwd: cwd,
            agent: agent,
            title: title,
            state: .known(status),
            inputAvailability: availability,
            age: age,
            activityAge: MobileActivityAge(
                secondsAtReceipt: ageSeconds(age),
                receivedAtMonotonicTime: fixtureReceiptTime
            ),
            lastActivity: last,
            executionProfile: executionProfile,
            workspaceTabID: [1, 7, 8].contains(number) ? UUID(uuidString: "D1000000-0000-0000-0000-000000000001") : nil,
            workspaceTabTitle: [1, 7, 8].contains(number)
                ? "Release preparation — changelog, signing, and TestFlight verification" : nil,
            isFlaggedForLater: isFlaggedForLater,
            turnElapsed: turnElapsedSeconds.map {
                MobileActivityAge(secondsAtReceipt: $0, receivedAtMonotonicTime: fixtureReceiptTime)
            },
            lastTurnDuration: lastTurnDuration,
            waiting: waiting
        )
    }

    private static func ageSeconds(_ age: String) -> Int {
        if age == "now" { return 0 }
        guard let unit = age.last, let value = Int(age.dropLast()) else { return .max }
        switch unit {
        case "m": return value * 60
        case "h": return value * 60 * 60
        case "d": return value * 24 * 60 * 60
        default: return .max
        }
    }

    private static let fixtureReceiptTime = ProcessInfo.processInfo.systemUptime
}

// MARK: - Session start

public extension ToasttyMobileFixture {
    /// What a Mac would offer for a new session in `workspace`: three agents
    /// that can start and one that cannot, so the sheet's states are all
    /// reachable without a Mac.
    static func sessionStartOptions(for workspace: MobileWorkspace?) -> RemoteSessionStartOptionsResponse {
        guard let workspace else {
            return RemoteSessionStartOptionsResponse(permission: .allowed, workspace: .notFound)
        }
        return RemoteSessionStartOptionsResponse(
            permission: .allowed,
            workspace: .available,
            launchDirectory: workspace.conversations.lazy.compactMap(\.cwd).first
                ?? "~/GiantThings/repos/\(workspace.title)",
            agents: [
                RemoteSessionStartAgent(
                    profileID: "claude",
                    displayName: "Claude",
                    availability: .available,
                    supportsModel: true,
                    recentModels: ["claude-opus-5-5", "claude-fable-5-1"],
                    reasoningEfforts: ["low", "medium", "high", "xhigh"]
                ),
                RemoteSessionStartAgent(
                    profileID: "codex",
                    displayName: "Codex",
                    availability: .available,
                    supportsModel: true,
                    recentModels: ["gpt-6.1-sol"],
                    reasoningEfforts: ["low", "medium", "high", "xhigh"]
                ),
                RemoteSessionStartAgent(
                    profileID: "cursor",
                    displayName: "Cursor",
                    availability: .available,
                    supportsModel: true,
                    recentModels: ["auto"],
                    reasoningEfforts: []
                ),
                RemoteSessionStartAgent(
                    profileID: "pi",
                    displayName: "Pi",
                    availability: .notInstalled,
                    supportsModel: true
                ),
            ],
            supportsAttachments: true
        )
    }

    /// What a Mac would offer for a new task: its top-level workspaces,
    /// two agents, and a Frequent list as quick entry would rank it.
    static func taskCreateOptions(workspaces: [MobileWorkspace]) -> RemoteTaskCreateOptionsResponse {
        RemoteTaskCreateOptionsResponse(
            permission: .allowed,
            workspaces: workspaces.map { RemoteTaskCreateWorkspace(id: $0.id, title: $0.title) },
            defaultWorkspaceID: workspaces.first?.id,
            agents: [
                RemoteSessionStartAgent(
                    profileID: "claude",
                    displayName: "Claude",
                    availability: .available,
                    supportsModel: true,
                    recentModels: ["claude-opus-5-5", "claude-sonnet-5-5"],
                    reasoningEfforts: ["low", "medium", "high", "xhigh", "max"]
                ),
                RemoteSessionStartAgent(
                    profileID: "codex",
                    displayName: "Codex",
                    availability: .available,
                    supportsModel: true,
                    recentModels: ["gpt-6.1-sol"],
                    reasoningEfforts: ["low", "medium", "high", "xhigh"]
                ),
            ],
            frequentPresets: [
                RemoteTaskPreset(profileID: "claude", model: "claude-opus-5-5", effort: "xhigh"),
                RemoteTaskPreset(profileID: "codex", model: "gpt-6.1-sol", effort: "high"),
                RemoteTaskPreset(profileID: "claude", model: "claude-sonnet-5-5"),
            ],
            defaultPreset: RemoteTaskPreset(profileID: "codex", model: "gpt-6.1-sol", effort: "high"),
            supportsAttachments: true
        )
    }

    /// The session a fixture start adds to `workspace`, as the Mac's next
    /// snapshot would list it.
    static func startedConversation(
        id: UUID,
        request: RemoteSessionStartRequest,
        agentDisplayName: String,
        workspace: MobileWorkspace
    ) -> MobileConversation {
        let profile = RemoteSessionExecutionProfile(
            modelIdentifier: request.model,
            reasoningEffort: request.reasoningEffort
        )
        return MobileConversation(
            id: id,
            workspaceID: workspace.id,
            workspaceTitle: workspace.title,
            cwd: sessionStartOptions(for: workspace).launchDirectory,
            agent: AgentKind(rawValue: request.profileID) ?? .claude,
            title: "New \(agentDisplayName) session",
            state: MobileSessionStatus.working,
            inputAvailability: .unavailable(reason: "working"),
            age: "now",
            activityAge: MobileActivityAge(
                secondsAtReceipt: 0,
                receivedAtMonotonicTime: ProcessInfo.processInfo.systemUptime
            ),
            lastActivity: ([request.text] + request.attachments.map(\.filename))
                .filter { $0.isEmpty == false }
                .joined(separator: "\n"),
            executionProfile: profile.isEmpty ? nil : profile,
            turnElapsed: MobileActivityAge(
                secondsAtReceipt: 0,
                receivedAtMonotonicTime: ProcessInfo.processInfo.systemUptime
            )
        )
    }
}
