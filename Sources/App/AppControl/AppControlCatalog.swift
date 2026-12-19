import CoreState
import Foundation

enum AppControlActionID: String, CaseIterable, Sendable {
    case windowCreate = "window.create"
    case windowSidebarToggle = "window.sidebar.toggle"
    case workspaceCreate = "workspace.create"
    case workspaceSelect = "workspace.select"
    case workspaceMove = "workspace.move"
    case workspaceRename = "workspace.rename"
    case workspaceSetAnnotation = "workspace.set-annotation"
    case workspaceClearAnnotation = "workspace.clear-annotation"
    case workspaceSetParent = "workspace.set-parent"
    case workspaceSetDone = "workspace.set-done"
    case workspaceClearDone = "workspace.clear-done"
    case workspaceClose = "workspace.close"
    case workspaceTabCreate = "workspace.tab.create"
    case workspaceTabSelect = "workspace.tab.select"
    case workspaceTabMove = "workspace.tab.move"
    case workspaceTabSelectPrevious = "workspace.tab.select-previous"
    case workspaceTabSelectNext = "workspace.tab.select-next"
    case workspaceTabRename = "workspace.tab.rename"
    case workspaceTabClose = "workspace.tab.close"
    case workspaceReopenLastClosedPanel = "workspace.reopen-last-closed-panel"
    case panelFocusNextUnreadOrActive = "panel.focus-next-unread-or-active"
    case workspaceSplitHorizontal = "workspace.split.horizontal"
    case workspaceSplitVertical = "workspace.split.vertical"
    case workspaceSplitRight = "workspace.split.right"
    case workspaceSplitDown = "workspace.split.down"
    case workspaceSplitLeft = "workspace.split.left"
    case workspaceSplitUp = "workspace.split.up"
    case workspaceSplitRightWithProfile = "workspace.split.right.with-profile"
    case workspaceSplitDownWithProfile = "workspace.split.down.with-profile"
    case panelClose = "panel.close"
    case workspaceFocusSlotPrevious = "workspace.focus-slot.previous"
    case workspaceFocusSlotNext = "workspace.focus-slot.next"
    case workspaceFocusSlotLeft = "workspace.focus-slot.left"
    case workspaceFocusSlotRight = "workspace.focus-slot.right"
    case workspaceFocusSlotUp = "workspace.focus-slot.up"
    case workspaceFocusSlotDown = "workspace.focus-slot.down"
    case workspaceFocusPanel = "workspace.focus-panel"
    case workspaceResizeSplitLeft = "workspace.resize-split.left"
    case workspaceResizeSplitRight = "workspace.resize-split.right"
    case workspaceResizeSplitUp = "workspace.resize-split.up"
    case workspaceResizeSplitDown = "workspace.resize-split.down"
    case workspaceEqualizeSplits = "workspace.equalize-splits"
    case panelCreateBrowser = "panel.create.browser"
    case panelBrowserReload = "panel.browser.reload"
    case panelCreateLocalDocument = "panel.create.local-document"
    case panelScratchpadSetContent = "panel.scratchpad.set-content"
    case panelScratchpadPatchContent = "panel.scratchpad.patch-content"
    case panelScratchpadRebind = "panel.scratchpad.rebind"
    case panelScratchpadExport = "panel.scratchpad.export"
    case panelScratchpadUpdateMetadata = "panel.scratchpad.update-metadata"
    case panelScratchpadMakeDefault = "panel.scratchpad.make-default"
    case panelScratchpadUnbind = "panel.scratchpad.unbind"
    case panelLocalDocumentSearchStart = "panel.local-document.search.start"
    case panelLocalDocumentSearchUpdateQuery = "panel.local-document.search.update-query"
    case panelLocalDocumentSearchNext = "panel.local-document.search.next"
    case panelLocalDocumentSearchPrevious = "panel.local-document.search.previous"
    case panelLocalDocumentSearchHide = "panel.local-document.search.hide"
    case panelFocusModeToggle = "panel.focus-mode.toggle"
    case appFontIncrease = "app.font.increase"
    case appFontDecrease = "app.font.decrease"
    case appFontReset = "app.font.reset"
    case appMarkdownTextIncrease = "app.markdown-text.increase"
    case appMarkdownTextDecrease = "app.markdown-text.decrease"
    case appMarkdownTextReset = "app.markdown-text.reset"
    case appBrowserZoomIncrease = "app.browser-zoom.increase"
    case appBrowserZoomDecrease = "app.browser-zoom.decrease"
    case appBrowserZoomReset = "app.browser-zoom.reset"
    case agentLaunch = "agent.launch"
    case configReload = "config.reload"
    case terminalSendText = "terminal.send-text"
    case terminalDropImageFiles = "terminal.drop-image-files"
    case sessionExitAfterTurn = "session.exit-after-turn"
    case taskCreate = "task.create"
    case taskRetry = "task.retry"
    case taskRestartAgent = "task.restart-agent"
    case taskRecoverFable = "task.recover-fable"
    case taskDelete = "task.delete"
    case taskSetWorkspace = "task.set-workspace"
    case taskSetRelease = "task.set-release"
    case taskStartWork = "task.start-work"
    case taskSend = "task.send"
    case taskWatch = "task.watch"
    case taskUnwatch = "task.unwatch"
    case taskMerge = "task.merge"
    case taskRequestMerge = "task.request-merge"
    case taskCancelMerge = "task.cancel-merge"
    case taskCleanUp = "task.clean-up"
    case taskReadyForReview = "task.ready-for-review"
    case taskNeedsReply = "task.needs-reply"
    case taskAnswer = "task.answer"
    case taskWaiting = "task.waiting"
    case taskProductionDown = "task.production-down"
    case taskMarkDone = "task.mark-done"
    case taskArchive = "task.archive"
    case taskRelease = "task.release"
    case taskReleaseComplete = "task.release-complete"
    case taskAdopt = "task.adopt"
    case coordinatorOpen = "coordinator.open"
    case coordinatorRestart = "coordinator.restart"
    case coordinatorSend = "coordinator.send"
    case coordinatorReply = "coordinator.reply"
    case coordinatorAnswerQuestion = "coordinator.answer-question"
    case coordinatorWake = "coordinator.wake"
    case coordinatorWatch = "coordinator.watch"
    case webhookAdd = "webhook.add"
    case webhookSet = "webhook.set"
    case webhookRemove = "webhook.remove"
    case webhookTest = "webhook.test"
    case windowTasksShow = "window.tasks.show"
    case windowTasksHide = "window.tasks.hide"
    case windowSidebarSetSegment = "window.sidebar.set-segment"
    #if os(Linux)
    // Linux-first workspace page.
    case workspaceScratchpadKeep = "workspace.scratchpad.keep"
    case workspaceScratchpadOpen = "workspace.scratchpad.open"
    case workspaceScratchpadExport = "workspace.scratchpad.export"
    case workspaceScratchpadDelete = "workspace.scratchpad.delete"
    case workspaceSynopsisSet = "workspace.synopsis.set"
    case workspaceTaskContextSet = "workspace.task-context.set"
    #endif

    static func resolve(_ rawValue: String) -> Self? {
        if let action = Self(rawValue: rawValue) {
            return action
        }
        return allCases.first { $0.aliases.contains(rawValue) }
    }

    var aliases: [String] {
        switch self {
        case .windowSidebarToggle:
            return ["window.toggle-sidebar"]
        case .workspaceCreate:
            return ["sidebar.workspaces.new"]
        case .workspaceTabCreate:
            return ["workspace.tab.new"]
        case .panelFocusNextUnreadOrActive:
            return ["workspace.focus-next-unread-or-active"]
        case .panelClose:
            return ["workspace.close-focused-panel"]
        case .panelCreateLocalDocument:
            return ["panel.create.localDocument", "panel.create.markdown"]
        case .panelScratchpadSetContent:
            return ["panel.scratchpad.setContent"]
        case .panelScratchpadPatchContent:
            return ["panel.scratchpad.patchContent"]
        case .panelScratchpadRebind:
            return ["panel.scratchpad.bind"]
        case .panelLocalDocumentSearchStart:
            return ["panel.markdown.search.start"]
        case .panelLocalDocumentSearchUpdateQuery:
            return ["panel.markdown.search.update-query"]
        case .panelLocalDocumentSearchNext:
            return ["panel.markdown.search.next"]
        case .panelLocalDocumentSearchPrevious:
            return ["panel.markdown.search.previous"]
        case .panelLocalDocumentSearchHide:
            return ["panel.markdown.search.hide"]
        case .panelFocusModeToggle:
            return ["topbar.toggle.focused-panel"]
        case .appMarkdownTextIncrease:
            return ["app.markdown_text.increase"]
        case .appMarkdownTextDecrease:
            return ["app.markdown_text.decrease"]
        case .appMarkdownTextReset:
            return ["app.markdown_text.reset"]
        case .appBrowserZoomIncrease:
            return ["app.browser_zoom.increase"]
        case .appBrowserZoomDecrease:
            return ["app.browser_zoom.decrease"]
        case .appBrowserZoomReset:
            return ["app.browser_zoom.reset"]
        #if os(Linux)
        case .workspaceScratchpadKeep:
            return ["workspace.scratchpad.promote"]
        #endif
        default:
            return []
        }
    }

    var descriptor: AppControlCommandDescriptor {
        switch self {
        #if os(Linux)
        case .workspaceScratchpadKeep:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Keep a Scratchpad in its top-level workspace (Linux). The workspace gets its own copy, listed on its workspace page and by workspace.scratchpad.list. While the source's task space stays open, every change to the source copies over; after that the copy stays as it was last, until workspace.scratchpad.delete. Name the Scratchpad by panelID, or by sessionID with an optional documentID (the session's default when omitted). Keeping one already kept returns that copy with created=false.",
                selectors: [.panelID],
                parameters: [.sessionID(required: false), .scratchpadDocumentID(required: false)],
                aliases: aliases
            )
        case .workspaceScratchpadOpen:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Open a workspace's kept Scratchpad in that workspace's right panel, or select the tab that shows it (Linux). Changes the user's view: use only when the user asked.",
                selectors: [.windowID, .workspaceID],
                parameters: [.scratchpadDocumentID(required: true)]
            )
        case .workspaceScratchpadExport:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Export a kept workspace Scratchpad's HTML to an app-chosen local file and return its filePath, documentID, revision and title (Linux).",
                selectors: [],
                parameters: [.scratchpadDocumentID(required: true)]
            )
        case .workspaceScratchpadDelete:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Delete a kept Scratchpad from its workspace and close the panels that show it (Linux). The task's own Scratchpad is not changed. Only when the user asked.",
                selectors: [],
                parameters: [.scratchpadDocumentID(required: true)]
            )
        case .workspaceSynopsisSet:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Set what a top-level workspace is about, shown at the top of its workspace page (Linux): a few plain sentences on its purpose and current state, then a short Recent work list of what its latest tasks did, at most 4,000 characters. Empty text clears it, and the page goes back to a summary Toastty makes from the tasks. A task space means its top-level workspace; a managed caller defaults to its own.",
                selectors: [.windowID, .workspaceID],
                parameters: [.text(required: true)]
            )
        case .workspaceTaskContextSet:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Save what a task's agent leaves for whoever continues its work (Linux): Markdown with the goal, what was done, where it stands, decisions, what remains, open questions and where to look, at most 8,000 characters. Continue as New Task attaches it to the new task, after the facts Toastty knows (request, branch, pull request, merge commit, kept Scratchpads). Writing again replaces it; empty text clears it. Without taskID, a task's agent writes its own task's.",
                selectors: [],
                parameters: [.taskID(required: false), .text(required: true)]
            )
        #endif
        case .windowCreate:
            return .init(id: rawValue, kind: .action, summary: "Create a new window.", selectors: [.windowID])
        case .windowSidebarToggle:
            return .init(id: rawValue, kind: .action, summary: "Toggle sidebar visibility for a window.", selectors: [.windowID], aliases: aliases)
        case .workspaceCreate:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Create a workspace in a window. When a managed session calls this, the new workspace nests under the caller's workspace as a task space unless parent=none.",
                selectors: [.windowID],
                parameters: [.title(required: false), .activate(required: false), .workspaceParent(required: false)],
                aliases: aliases
            )
        case .workspaceSelect:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Change the user's visible workspace by ID or 1-based index. Use only for user-authorized navigation, not inspection or verification.",
                selectors: [.windowID, .workspaceID],
                parameters: [
                    .index(summary: "1-based workspace index in the target window.", required: false),
                    .focusUnreadSessionPanel(required: false),
                ]
            )
        case .workspaceMove:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Move a workspace from one 1-based index to another within the target window.",
                selectors: [.windowID],
                parameters: [
                    .index(summary: "1-based source workspace index in the target window.", required: true),
                    .toIndex(summary: "1-based destination workspace index in the target window.", required: true),
                ]
            )
        case .workspaceRename:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Rename a workspace.",
                selectors: [.windowID, .workspaceID],
                parameters: [.title(required: true)]
            )
        case .workspaceSetAnnotation:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Set or update a structured annotation chip under a workspace name. The github-pr key requires workspaceID. A release task's own managed session can set its preparation PR.",
                selectors: [.windowID, .workspaceID],
                parameters: [
                    .annotationKey(required: true),
                    .annotationText(required: true),
                    .annotationURL(required: false),
                    .annotationColor(required: false),
                    .annotationPrimary(required: false),
                ]
            )
        case .workspaceClearAnnotation:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Remove a workspace annotation chip by key. The github-pr key requires workspaceID.",
                selectors: [.windowID, .workspaceID],
                parameters: [.annotationKey(required: true)]
            )
        case .workspaceSetParent:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Nest a workspace under a top-level workspace in the same window as a task space, or detach it with parent=none. Nesting stays one level deep, so a parent that is itself a task space resolves to its root.",
                selectors: [.windowID, .workspaceID],
                parameters: [.workspaceParent(required: true)]
            )
        case .workspaceSetDone:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Mark a task space's task done, shown as a check on its row. Targets the calling agent's own workspace when no workspace is given; a top-level workspace is rejected, and so is a task with an open pull request or a merge under way, which finishes through Merge or Archive. An agent in the workspace starting new work clears the mark, except while a merge waits for checks.",
                selectors: [.windowID, .workspaceID]
            )
        case .workspaceClearDone:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Clear a workspace's done mark. Targets the calling agent's own workspace when no workspace is given.",
                selectors: [.windowID, .workspaceID]
            )
        case .workspaceClose:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Close a workspace. Its task spaces stay open as top-level workspaces.",
                selectors: [.windowID, .workspaceID],
                parameters: [
                    .init(
                        name: "requireDone",
                        summary: "true to refuse unless the workspace is still marked done: new work since the mark was set clears it.",
                        valueType: .boolean,
                        required: false
                    ),
                    .init(
                        name: "requirePullRequest",
                        summary: "Only close if the workspace still links to this pull request and has no unsaved documents.",
                        valueType: .string,
                        required: false
                    ),
                ]
            )
        case .workspaceTabCreate:
            return .init(id: rawValue, kind: .action, summary: "Create a terminal tab and return workspaceID, tabID and panelID. Managed callers default to their own workspace.", selectors: [.windowID, .workspaceID], parameters: [.terminalCreationActivation(required: false)], aliases: aliases)
        case .workspaceTabSelect:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Change the selected workspace tab by ID or 1-based index. Use only for user-authorized navigation, not inspection or verification.",
                selectors: [.windowID, .workspaceID],
                parameters: [.tabID(required: false), .index(summary: "1-based tab index in the target workspace.", required: false)]
            )
        case .workspaceTabMove:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Move a tab from one 1-based index to another within the target workspace.",
                selectors: [.windowID, .workspaceID],
                parameters: [
                    .index(summary: "1-based source tab index in the target workspace.", required: true),
                    .toIndex(summary: "1-based destination tab index in the target workspace.", required: true),
                ]
            )
        case .workspaceTabSelectPrevious:
            return .init(id: rawValue, kind: .action, summary: "Change the selected tab to the previous tab in the target workspace. Use only for user-authorized navigation.", selectors: [.windowID, .workspaceID])
        case .workspaceTabSelectNext:
            return .init(id: rawValue, kind: .action, summary: "Change the selected tab to the next tab in the target workspace. Use only for user-authorized navigation.", selectors: [.windowID, .workspaceID])
        case .workspaceTabRename:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Rename the selected or explicit tab.",
                selectors: [.windowID, .workspaceID],
                parameters: [.tabID(required: false), .index(summary: "1-based tab index in the target workspace.", required: false), .title(required: true)]
            )
        case .workspaceTabClose:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Close the selected or explicit tab.",
                selectors: [.windowID, .workspaceID],
                parameters: [.tabID(required: false), .index(summary: "1-based tab index in the target workspace.", required: false)]
            )
        case .workspaceReopenLastClosedPanel:
            return .init(id: rawValue, kind: .action, summary: "Reopen the most recently closed panel.", selectors: [.windowID, .workspaceID])
        case .panelFocusNextUnreadOrActive:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Foreground navigation: focus the next unread or active session panel, possibly switching workspace, tab, or window.",
                selectors: [.windowID],
                aliases: aliases
            )
        case .workspaceSplitHorizontal:
            return terminalSplitDescriptor(summary: "Create a terminal split horizontally.")
        case .workspaceSplitVertical:
            return terminalSplitDescriptor(summary: "Create a terminal split vertically.")
        case .workspaceSplitRight:
            return terminalSplitDescriptor(summary: "Create a terminal split to the right.")
        case .workspaceSplitDown:
            return terminalSplitDescriptor(summary: "Create a terminal split downward.")
        case .workspaceSplitLeft:
            return terminalSplitDescriptor(summary: "Create a terminal split to the left.")
        case .workspaceSplitUp:
            return terminalSplitDescriptor(summary: "Create a terminal split upward.")
        case .workspaceSplitRightWithProfile:
            return terminalSplitDescriptor(summary: "Split right with a terminal profile.", withProfile: true)
        case .workspaceSplitDownWithProfile:
            return terminalSplitDescriptor(summary: "Split down with a terminal profile.", withProfile: true)
        case .panelClose:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Close the focused panel without interactive confirmation.",
                selectors: [.windowID, .workspaceID],
                parameters: [.terminateRunningProcess(required: false)],
                aliases: aliases
            )
        case .workspaceFocusSlotPrevious:
            return .init(id: rawValue, kind: .action, summary: "Focus the previous slot.", selectors: [.windowID, .workspaceID])
        case .workspaceFocusSlotNext:
            return .init(id: rawValue, kind: .action, summary: "Focus the next slot.", selectors: [.windowID, .workspaceID])
        case .workspaceFocusSlotLeft:
            return .init(id: rawValue, kind: .action, summary: "Focus the slot to the left.", selectors: [.windowID, .workspaceID])
        case .workspaceFocusSlotRight:
            return .init(id: rawValue, kind: .action, summary: "Focus the slot to the right.", selectors: [.windowID, .workspaceID])
        case .workspaceFocusSlotUp:
            return .init(id: rawValue, kind: .action, summary: "Focus the slot above.", selectors: [.windowID, .workspaceID])
        case .workspaceFocusSlotDown:
            return .init(id: rawValue, kind: .action, summary: "Focus the slot below.", selectors: [.windowID, .workspaceID])
        case .workspaceFocusPanel:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Foreground navigation: focus a panel by panel ID within the target workspace and select the tab containing it. Use only for user-authorized navigation, not inspection or verification.",
                selectors: [.windowID, .workspaceID],
                parameters: [.panelID(required: true)]
            )
        case .workspaceResizeSplitLeft:
            return .init(id: rawValue, kind: .action, summary: "Resize the focused split to the left.", selectors: [.windowID, .workspaceID], parameters: [.amount(required: false)])
        case .workspaceResizeSplitRight:
            return .init(id: rawValue, kind: .action, summary: "Resize the focused split to the right.", selectors: [.windowID, .workspaceID], parameters: [.amount(required: false)])
        case .workspaceResizeSplitUp:
            return .init(id: rawValue, kind: .action, summary: "Resize the focused split upward.", selectors: [.windowID, .workspaceID], parameters: [.amount(required: false)])
        case .workspaceResizeSplitDown:
            return .init(id: rawValue, kind: .action, summary: "Resize the focused split downward.", selectors: [.windowID, .workspaceID], parameters: [.amount(required: false)])
        case .workspaceEqualizeSplits:
            return .init(id: rawValue, kind: .action, summary: "Equalize split ratios in the target workspace.", selectors: [.windowID, .workspaceID])
        case .panelCreateBrowser:
            return .init(id: rawValue, kind: .action, summary: "Create a browser panel.", selectors: [.windowID, .workspaceID], parameters: [.placement(required: false), .url(required: false)])
        case .panelCreateLocalDocument:
            return .init(id: rawValue, kind: .action, summary: "Open a local document panel.", selectors: [.windowID, .workspaceID], parameters: [.filePath(required: true), .placement(required: false)], aliases: aliases)
        case .panelScratchpadSetContent:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Create or update a session Scratchpad. documentID selects a bound document; omit it to use the default.",
                selectors: [],
                parameters: [
                    .sessionID(required: true),
                    .scratchpadDocumentID(required: false),
                    .filePath(summary: "HTML file to render in the session Scratchpad.", required: false),
                    .content(required: false),
                    .title(required: false),
                    .scratchpadPurpose(required: false),
                    .expectedRevision(required: false),
                    .scratchpadCreatePolicy(required: false),
                ],
                aliases: aliases
            )
        case .panelScratchpadPatchContent:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Patch a bound Scratchpad by documentID, or the session default when omitted.",
                selectors: [],
                parameters: [
                    .sessionID(required: true),
                    .scratchpadDocumentID(required: false),
                    .patch(required: true),
                    .expectedRevision(required: true),
                ],
                aliases: aliases
            )
        case .panelScratchpadRebind:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Rebind a Scratchpad panel to another active managed session in the same workspace tab.",
                selectors: [.windowID, .workspaceID, .panelID],
                parameters: [.sessionID(required: true)],
                aliases: aliases
            )
        case .panelScratchpadExport:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Export Scratchpad HTML to an app-chosen local file path.",
                selectors: [.windowID, .workspaceID, .panelID],
                parameters: [.sessionID(required: false), .scratchpadDocumentID(required: false)]
            )
        case .panelScratchpadUpdateMetadata:
            return .init(
                id: rawValue, kind: .action,
                summary: "Edit a bound Scratchpad title or purpose without replacing HTML. Empty values clear metadata; omitted values are preserved.",
                selectors: [],
                parameters: [.sessionID(required: true), .scratchpadDocumentID(required: true), .title(required: false), .scratchpadPurpose(required: false), .expectedRevision(required: false)]
            )
        case .panelScratchpadMakeDefault:
            return .init(
                id: rawValue, kind: .action, summary: "Make a bound Scratchpad the default for session-only commands.",
                selectors: [], parameters: [.sessionID(required: true), .scratchpadDocumentID(required: true)]
            )
        case .panelScratchpadUnbind:
            return .init(
                id: rawValue, kind: .action, summary: "Remove a session binding while keeping the Scratchpad open and its content saved.",
                selectors: [], parameters: [.sessionID(required: true), .scratchpadDocumentID(required: true)]
            )
        case .panelLocalDocumentSearchStart:
            return .init(id: rawValue, kind: .action, summary: "Show find for a local-document panel.", selectors: [.windowID, .workspaceID, .panelID], aliases: aliases)
        case .panelLocalDocumentSearchUpdateQuery:
            return .init(id: rawValue, kind: .action, summary: "Update the active local-document find query.", selectors: [.windowID, .workspaceID, .panelID], parameters: [.query(required: true)], aliases: aliases)
        case .panelLocalDocumentSearchNext:
            return .init(id: rawValue, kind: .action, summary: "Advance to the next local-document find match.", selectors: [.windowID, .workspaceID, .panelID], aliases: aliases)
        case .panelLocalDocumentSearchPrevious:
            return .init(id: rawValue, kind: .action, summary: "Move to the previous local-document find match.", selectors: [.windowID, .workspaceID, .panelID], aliases: aliases)
        case .panelLocalDocumentSearchHide:
            return .init(id: rawValue, kind: .action, summary: "Hide find for a local-document panel.", selectors: [.windowID, .workspaceID, .panelID], aliases: aliases)
        case .panelFocusModeToggle:
            return .init(id: rawValue, kind: .action, summary: "Toggle focused panel mode.", selectors: [.windowID, .workspaceID], aliases: aliases)
        case .appFontIncrease:
            return .init(id: rawValue, kind: .action, summary: "Increase terminal font size for a window.", selectors: [.windowID])
        case .appFontDecrease:
            return .init(id: rawValue, kind: .action, summary: "Decrease terminal font size for a window.", selectors: [.windowID])
        case .appFontReset:
            return .init(id: rawValue, kind: .action, summary: "Reset terminal font size for a window.", selectors: [.windowID])
        case .appMarkdownTextIncrease:
            return .init(id: rawValue, kind: .action, summary: "Increase local-document text scale for a window.", selectors: [.windowID], aliases: aliases)
        case .appMarkdownTextDecrease:
            return .init(id: rawValue, kind: .action, summary: "Decrease local-document text scale for a window.", selectors: [.windowID], aliases: aliases)
        case .appMarkdownTextReset:
            return .init(id: rawValue, kind: .action, summary: "Reset local-document text scale for a window.", selectors: [.windowID], aliases: aliases)
        case .panelBrowserReload:
            return .init(id: rawValue, kind: .action, summary: "Reload a browser without changing selection or focus. Requires panelID; completion is reported by panel.browser.state.", selectors: [.panelID])
        case .appBrowserZoomIncrease:
            return .init(id: rawValue, kind: .action, summary: "Increase browser zoom for a browser panel.", selectors: [.windowID, .workspaceID, .panelID], aliases: aliases)
        case .appBrowserZoomDecrease:
            return .init(id: rawValue, kind: .action, summary: "Decrease browser zoom for a browser panel.", selectors: [.windowID, .workspaceID, .panelID], aliases: aliases)
        case .appBrowserZoomReset:
            return .init(id: rawValue, kind: .action, summary: "Reset browser zoom for a browser panel.", selectors: [.windowID, .workspaceID, .panelID], aliases: aliases)
        case .agentLaunch:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Launch an agent profile into a terminal without changing selection or keyboard focus. Managed callers default to their own workspace and tab. Prefer the panelID returned by creation.",
                selectors: [.windowID, .workspaceID, .panelID],
                parameters: [
                    .profileID(required: true),
                    .tabID(required: false),
                    .cwd(required: false),
                    .environment(required: false),
                    .model(required: false),
                    .reasoningEffort(required: false),
                    .initialCommands(required: false),
                    .initialPrompt(required: false),
                    .forkFromSessionID(required: false),
                    .additionalDirectories(required: false),
                ]
            )
        case .configReload:
            return .init(id: rawValue, kind: .action, summary: "Reload Toastty configuration and profiles.", selectors: [])
        case .terminalSendText:
            return .init(id: rawValue, kind: .action, summary: "Send text to a terminal panel, optionally only when it still hosts an expected managed session.", selectors: [.windowID, .workspaceID, .panelID], parameters: [.text(required: true), .submit(required: false), .expectedSessionID(required: false), .allowUnavailable(required: false)])
        case .terminalDropImageFiles:
            return .init(id: rawValue, kind: .action, summary: "Drop local files into a terminal panel.", selectors: [.windowID, .workspaceID, .panelID], parameters: [.files(required: true), .cwd(required: false), .allowUnavailable(required: false)])
        case .sessionExitAfterTurn:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "When the running turn of the panel's managed Claude Code or Codex session completes, type the agent's native /exit. Skipped if anyone typed into the session or sent it a phone message during the turn, or if the turn ends without completing. Requires the session to be in a running turn in a top-level workspace; sessions in task spaces are refused.",
                selectors: [.windowID, .workspaceID, .panelID],
                parameters: [.expectedSessionID(required: true)]
            )
        case .taskCreate:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Create a task. Toastty saves it, makes a task space under the workspace, and starts the agent there with the prompt, the text as written and the attached files. With startWork=true, the agent starts in a new git worktree instead of the project directory. With fork=true, from a Claude Code or Codex session, the agent starts as a fork of the caller's conversation once the caller's turn ends; the caller keeps running. Returns taskID at once, while setup continues; poll task.get for its state. workspace defaults to the calling agent's workspace. [defaults] in ~/.toastty/tasks.toml fills an agent, model or effort the request leaves out. A task with no workspace waits in Needs you until one is picked with task.set-workspace. A repeated clientRequestID from the same caller returns the first task.",
                selectors: [],
                parameters: [
                    .taskText(required: false),
                    .taskFiles(required: false),
                    .taskClientRequestID(required: false),
                    .taskTitle(required: false),
                    .taskSlug(required: false),
                    .taskWorkspace(required: false),
                    .init(name: "rootDirectory", summary: "A project directory, instead of workspace: the open top-level workspace on it, or a new one that Toastty opens once the other checks pass. Absolute or starting with ~.", valueType: .string, required: false),
                    .init(name: "newProject", summary: "true makes rootDirectory a new project first: Toastty makes the folder in a parent folder that exists, an empty git repository and a first empty commit. The folder must be missing or empty; Toastty never writes into a folder with files.", valueType: .boolean, required: false),
                    .init(name: "externalRef", summary: "The issue or report the task came from, such as github:owner/repo#123: printable ASCII with no spaces, at most 128 characters. task.get and task.list return it.", valueType: .string, required: false),
                    .init(name: "externalURL", summary: "The http or https page of externalRef.", valueType: .string, required: false),
                    .taskAgent(required: false),
                    .taskModel(required: false),
                    .taskEffort(required: false),
                    .taskPrompt(required: false),
                    .taskStartWork(required: false),
                    .taskBase(required: false),
                    .taskBranchPrefix(required: false),
                    .taskFork(required: false),
                ]
            )
        case .taskStartWork:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Move the calling agent's task into its own git worktree. Toastty fetches the base, adds the worktree next to the main checkout on branch <prefix>/<slug>, and runs the workspace's create_hook. Once the caller's turn ends, it forks the caller's Claude Code or Codex conversation into a new terminal in the worktree, waits for the fork's own conversation, then closes the caller's pane. Other agents start fresh there and the caller stays. Returns taskID at once; end the turn so the move can continue. From a session that is not a task's, it makes the task first: a top-level workspace gets a new task space.",
                selectors: [],
                parameters: [
                    .taskBase(required: false),
                    .taskBranchPrefix(required: false),
                    .taskTitle(required: false),
                    .taskSlug(required: false),
                ]
            )
        case .taskRetry:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Run setup again for a task whose setup failed, or a move into a worktree that failed. It continues from the last step that finished. A task without a workspace still waits for one.",
                selectors: [],
                parameters: [.taskID(required: true)]
            )
        case .taskRestartAgent:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Resume a started task's saved conversation in its task space. Refuses a running agent, an occupied terminal, or a missing conversation. The result confirms that Toastty submitted the resume command. The coordinator may supply an exact provider conversation ID to recover older Claude Code or Codex tasks that lack saved resume metadata.",
                selectors: [],
                parameters: [
                    .taskID(required: true),
                    .init(name: "conversationID", summary: "Exact provider conversation UUID for older tasks (coordinator only).", valueType: .string, required: false),
                ]
            )
        case .taskRecoverFable:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "The coordinator requests one recovery of a stopped Fable task on Opus 5.5 at high effort. The response confirms acceptance. Read agentState.modelRecovery in task.get for the resume result.",
                selectors: [],
                parameters: [
                    .taskID(required: true),
                    .init(name: "expectedSessionID", summary: "The failed managed session ID from task.get.", valueType: .string, required: true),
                ]
            )
        case .taskDelete:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Delete a task and its attachments and stop its setup. A task space that setup made is closed if nothing used it; otherwise it stays without its task link.",
                selectors: [],
                parameters: [.taskID(required: true)]
            )
        case .taskSetWorkspace:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Place a task that has not started in a workspace: an open one (workspace), a recently closed one (recentWorkspace, from task.workspace-choices), which Toastty opens again, or a project directory (rootDirectory), which Toastty opens as a new workspace unless the project is open. [defaults] fills any missing agent settings, and setup starts.",
                selectors: [],
                parameters: [
                    .taskID(required: true),
                    .taskWorkspace(required: false),
                    .taskRecentWorkspace(required: false),
                    .taskRootDirectory(required: false),
                ]
            )
        case .taskSetRelease:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Save the user's request to release one task's work right after it merges, whatever the project's release rule says, or clear it. Toastty only saves the request and marks the task's rows; it starts no release. task.get and task.list report it as releaseAfterMerge, with the time of the first request, and it survives a relaunch. afterMerge=true saves it; asking again keeps the first time. afterMerge=false clears it, also on a task that has none. Saving is refused on a Done or archived task and on a release task. Without taskID, a task's agent sets it on its own task.",
                selectors: [],
                parameters: [
                    .taskID(required: false),
                    .init(name: "afterMerge", summary: "true asks for a release right after the task merges; false clears the request.", valueType: .boolean, required: true),
                ]
            )
        case .taskSend:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Give a message to a task's agent. Toastty finds the task's current agent session when it delivers, so the task ID keeps working after a relaunch, a fork or start-work. Toastty checks the agent first and types nothing into a permission prompt, a question, a dialog of Claude Code's own, or text that can still be in the agent's prompt. The result's delivery says what it did, and message says it in a sentence: an agent at its open prompt gets the message there (sent); a Claude Code or Codex agent in a turn gets it in that turn (steered); in every other case Toastty saves the message on the task, with a messageID, and types it at the agent's next open prompt (queued, with queuePosition, and delivered false). That is the result for an agent that cannot read during a turn, for a turn or a prompt that someone typed in, while a permission prompt, a question or a dialog is on screen, and when Toastty cannot tell within 5 seconds what the agent does, as for an agent whose conversation it does not follow; the prompt of such an agent can be open, and then the saved message is typed at once (sent, or sentUnconfirmed when the terminal did not confirm the Return key). A saved message goes before Toastty's other messages, one for each open prompt, oldest first, and a later send waits behind it. It waits only for an open prompt, also that of an agent that stopped with an error, and not for the task's question, a turn that a quit cut off, or a task that merged or is Done. Toastty drops it only when the task is archived. Fails, with nothing typed, when the task has no running agent, when the terminal does not take text that Toastty types now (a saved message stays queued then, and Toastty tries it again), and when the message must wait but 10 messages already wait or the task was archived; and says so when the text was typed but the terminal did not confirm the Return key. With queue=true, Toastty never types into a running turn: it saves the message on the task, with a messageID, and types it at the agent's next open prompt. That is at once when the agent is at its prompt and no earlier message waits (delivery sent, or sentUnconfirmed when the terminal did not confirm the Return key); otherwise when the agent's turn ends (queued, with queuePosition, and delivered false). One message is typed for each open prompt, in order, after Toastty's own watch, wake and merge lines and after the messages that a send without queue saved. A queued message waits while the agent works, waits for an approval or an answer (a permission prompt, a question or a dialog of Claude Code's own on screen), stopped with an error, or has text at its prompt that a typed message would join; while the task's question waits for the user (task.needs-reply); and while a quit cut off the agent's turn (agentState.interruptedAtQuit), until that turn goes on. It survives an agent restart and an app relaunch, and goes to the agent that works on the task then, as every saved message does. task.get lists the task's messages under queuedMessages, with steer true for one that a send without queue saved, and state queued, sent, sentUnconfirmed (typed once, never again) or dropped (for queue: the task merged, shipped, was marked Done or was archived first), and keeps each for 24 hours after it leaves the queue. While a message waits, its promptWait says what holds the prompt for it: hold (agentStarting, agentWorking, agentAsks, possibleDraft with typedAt, otherMessage for each message behind the next one, agentStopped, agentNotRunning, taskQuestion or turnCutOff) and reason in words; the queued result of a send has the same promptWait. A task.watch until idle fires only once no saved message waits, so a sender that watches after a send is told after the turn that read its message. Up to 10 messages wait for one task. A send with queue fails when the task has finished or has no running agent. Toastty types the text after a first line that names the sender, as coordinator.send does. Any unscoped caller may send to any task; a workspace-scoped session only to tasks it may see in task.list.",
                selectors: [],
                parameters: [
                    .taskID(required: true), .taskMessage(required: true), .taskSteer(required: false), .taskQueue(required: false),
                    .senderName(required: false),
                ]
            )
        case .coordinatorOpen:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Open the coordinator: one long-lived agent session in its own workspace, pinned at the top of the sidebar. The first call creates the workspace in the window (windowID; the selected window without it), with a terminal in the coordinator's folder, and starts the agent from the [coordinator] table of tasks.toml. Later calls select the workspace, and start the agent only when none runs there. Returns after the start attempt, with the coordinator.get fields, createdWorkspace and startedAgent. Fails with the reason when the agent does not start; a terminal that is busy with something else is left alone. The coordinator is not a task.",
                selectors: [.windowID],
                parameters: [
                    .init(name: "select", summary: "Select the coordinator's workspace. Defaults to true.", valueType: .boolean, required: false),
                ]
            )
        case .coordinatorRestart:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Start a fresh agent session for the coordinator in its workspace, without selecting it. An agent that still runs there is ended: the new session starts in a new terminal, and then the old terminal closes. A start that fails leaves the running agent alone. A terminal at its shell prompt is used again. Messages that wait in the coordinator's queue stay. Creates the workspace when there is none.",
                selectors: [.windowID],
                parameters: []
            )
        case .coordinatorSend:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Give the coordinator's agent a message. delivery is sent when the agent was at an open prompt and the text was typed and submitted there; sentUnconfirmed when the terminal did not confirm the Return key, after which later messages wait until a turn runs; queued, with position and hold, when it waits. Text waits while the agent works or waits for an approval (busy), while text the user typed in the coordinator's terminal may still be in its prompt (userDraft), while no agent runs (noSession), while the agent starts, and while the agent's conversation shows no open prompt after a stopped or failed turn (promptNotOpen). One message is typed for each open prompt, in order, through the queue that the coordinator's chat and Toastty's digests also use. The queue holds up to 50 messages: it survives an agent restart, and an app quit loses a message of this action. Toastty types the text after a first line that names the sender, which it takes from the caller and not from the text: the task whose space the calling session is in, else that session, else the name in from, marked as the caller's own, else a terminal command. The coordinator reads such a message as data from that sender, not as the user's input, unless its policy names that sender as one that passes on the user's decisions. A message from outside a task gets a messageID, a UUID, which the first line ends with (\"Message ID <uuid>.\"): the coordinator answers it with coordinator.reply, and the sender reads the answer with coordinator.replies. Toastty keeps the ID while the message waits and for 7 days after it types it. messageID is null for a message from a task, which the coordinator answers with task.send. Fails when there is no coordinator.",
                selectors: [],
                parameters: [.taskMessage(required: true), .senderName(required: false)]
            )
        case .coordinatorReply:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Reply to a message that coordinator.send brought from outside a task, named by the messageID that its first line ends with. Only the coordinator's own agent can reply. Toastty keeps the reply for 7 days, and the sender reads it with coordinator.replies. Each approved webhook whose events include coordinator_reply gets a coordinator.reply event with the reply's ID, the messageID and the sender's name, never the text. A message can have several replies, such as one that says the user was asked and one with the user's answer. The text is at most 16 KB. Returns replyID, messageID, repliedAt and webhookEvents, the number of events queued. Fails for a message that has no ID, such as a task's, or whose ID is older than 7 days.",
                selectors: [],
                parameters: [
                    .init(name: "messageID", summary: "The ID at the end of the message's first line.", valueType: .string, required: true),
                    .init(name: "text", summary: "The reply, for the sender. It leaves Toastty: the sender and any program on this Mac that runs toastty can read it.", valueType: .string, required: true),
                ]
            )
        case .coordinatorAnswerQuestion:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Answer the question card that the coordinator's agent shows now: pick a choice by its label, or answer in your own words. card names the card you read with coordinator.get (openQuestion.card); the action fails when another card shows, so an answer never lands on a later card. Pass exactly one of option and text. The card must ask one question; a permission prompt is not answered here. The agent receives the answer as text after the first line that coordinator.send writes for the same caller: the task whose space the calling session is in, else that session, else the name in from, marked as the caller's own, else a terminal command. So the coordinator reads the answer as that sender's, not as the user's, unless its policy names that sender as one that passes on the user's decisions. The user answers in the coordinator's chat or on a paired phone, without such a line. Returns card, header, question, options, chosenOption and answer, the text that the agent received. Fails when there is no coordinator, no open card, another open card, or no choice with that label.",
                selectors: [],
                parameters: [
                    .init(name: "card", summary: "The ID of the card to answer, as coordinator.get gives it in openQuestion.card.", valueType: .string, required: true),
                    .init(name: "option", summary: "The label of the choice to pick. A label that differs only in case also matches, when only one does.", valueType: .string, required: false),
                    .init(name: "text", summary: "An answer in your own words, in place of a choice.", valueType: .string, required: false),
                    .senderName(required: false),
                ]
            )
        case .coordinatorWake:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Set the coordinator's next check: the time when Toastty wakes it if nothing else does. Pass exactly one of inSeconds, at and clear. The time must be at least 1 minute from now. Toastty saves it across a relaunch, and a time that came while Toastty was quit wakes the coordinator once after the relaunch. Every wake that Toastty types removes the time: the coordinator sets or clears its next check in the turn that the wake starts. Toastty has no timer of its own: with no time set, only a task change that may need the coordinator wakes it: a task that moves into Needs you; an alert (a busy agent silent for 30 minutes, failing checks, checks pending for 30 minutes, or a turn that a quit cut off); a merge that the coordinator watches (coordinator.watch) or that the user asked to release right after; or the end of a task it watches. Other changes wait for the next wake. clear removes the time. With quiet, the coordinator also says that the wake turn it runs now needs nothing from the user: the chat folds the turn under Toastty's line, and its end marks nothing unread and sends no notification. quiet works only for the coordinator's own agent, in a turn that Toastty's last wake started and that no other message came into; otherwise the action fails and changes nothing. Returns the coordinator.get fields. Fails when there is no coordinator.",
                selectors: [],
                parameters: [
                    .init(name: "inSeconds", summary: "Wake the coordinator this many seconds from now.", valueType: .integer, required: false),
                    .init(name: "at", summary: "Wake the coordinator at this ISO 8601 time, such as 2026-11-09T18:30:00Z.", valueType: .string, required: false),
                    .init(name: "clear", summary: "Remove the time the coordinator set.", valueType: .boolean, required: false),
                    .init(name: "quiet", summary: "Mark the wake turn that runs now as one that needs nothing from the user. Defaults to false.", valueType: .boolean, required: false),
                ]
            )
        case .coordinatorWatch:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Watch a task or a project for the coordinator, or with remove=true stop. Pass exactly one of taskID and workspaceID. A watched task wakes the coordinator once when it merges or ends (Done, archived or deleted); the watch then ends. A watched project, named by its workspace or one of its subspaces, wakes the coordinator at every merge of its tasks, until the watch is removed. Watching again what is watched changes nothing. Up to 100 tasks and 100 projects. Toastty saves the watches with the coordinator's wake state; closing the coordinator's workspace drops them. Returns the coordinator.get fields. Fails when there is no coordinator.",
                selectors: [],
                parameters: [
                    .init(name: "taskID", summary: "The task to watch.", valueType: .string, required: false),
                    .init(name: "workspaceID", summary: "The project to watch: its workspace, or one of its subspaces.", valueType: .string, required: false),
                    .init(name: "remove", summary: "Stop watching it. Defaults to false.", valueType: .boolean, required: false),
                ]
            )
        case .taskWatch:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Be told once when a task reaches a condition. When it holds, Toastty sends a one-line message to the notified task's agent, as task.send does, so a waiting agent can end its turn instead of polling. idle means the agent finished a turn after the watch was made; waiting means it waits for an approval or an answer; a stage condition (ready-for-review, merged, to-ship, done) holds once task.get's stage reaches it and stays true after the task moves past it; archived holds only for an archived task. notifyTaskID defaults to the calling agent's own task. With wait=true, nothing is notified: the watch is kept in memory for a caller that polls task.watches, as toastty task watch --wait does. Saved watches survive a relaunch. A watch whose task is deleted or archived fires with that reason.",
                selectors: [],
                parameters: [.taskID(required: true), .taskWatchCondition(required: true), .taskNotifyTaskID(required: false), .taskWatchWait(required: false)]
            )
        case .taskUnwatch:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Cancel a watch made with task.watch.",
                selectors: [],
                parameters: [.taskWatchID(required: true)]
            )
        case .taskMerge:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Merge a task's pull request: what a merge skill calls once its checks pass. It records the user's acceptance, hands the merge to Toastty's merge owner, and waits up to 8 seconds for the pull request script's first answer: a refusal or a failure is an error with its reason; otherwise merge is waitingForChecks, cleaningUp (merged), or merging when the script has not answered yet. Toastty merges at the checkout's commit with GitHub's merge API (never auto-merge), waits for checks that still run, and after the agent's turn ends closes the task space, removes the worktree and deletes the branch. With head, it refuses unless the checkout is still at that commit. Without taskID, a task's agent merges its own task. Only an agent session in the task's task space, or in its parent task's task space, may call it; other callers use task.request-merge. Refused after the user cancelled the merge, for the agent turn that was checking it.",
                selectors: [],
                parameters: [.taskID(required: false), .taskHead(required: false)]
            )
        case .taskRequestMerge:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Accept a task's pull request for merging from outside the task, as the Merge button does: the task's agent gets the merge prompt, checks review threads, prerequisites and CI, then merges with task.merge or reports what blocks it. It always goes through the agent, even in a project with merge = \"direct\". Refused where the Merge button is not offered: no open pull request, no task space, or a merge under way. Toastty types the merge prompt only at the agent's open prompt; until then the returned task's merge is waitingForPrompt and its mergePromptWait says why (hold agentStarting, agentWorking, agentAsks, possibleDraft or otherMessage, and reason). After 30 minutes, or when the agent stops, the wait ends with mergeFailure, cause notDelivered.",
                selectors: [],
                parameters: [.taskID(required: true)]
            )
        case .taskCancelMerge:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Stop a merge the user accepted while the task's agent checks it or Toastty waits for GitHub's checks. Clears the acceptance and the task space's done mark. Refused while Toastty is merging or after the pull request merged.",
                selectors: [],
                parameters: [.taskID(required: false)]
            )
        case .taskCleanUp:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Try again a cleanup that stopped: after a merge (\"Merged · clean up?\"), an archive, or a release.",
                selectors: [],
                parameters: [.taskID(required: true)]
            )
        case .taskReadyForReview:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Mark a task's work, which has no pull request, ready for the user to review. The task waits in Needs you until the user marks it done. Without taskID, a task's agent marks its own task.",
                selectors: [],
                parameters: [.taskID(required: false)]
            )
        case .taskNeedsReply:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Mark that a task's agent is ending its turn with a question for the user. The question stays open until the user answers or the task withdraws it. Run it just before ending the turn. Without taskID, a task's agent marks its own task.",
                selectors: [],
                parameters: [
                    .taskID(required: false),
                    .init(name: "question", summary: "The question in a few words; the task's row shows it.", valueType: .string, required: false),
                    .init(name: "approval", summary: "Show Approve and Decline for this task's own question in Coordinator chat.", valueType: .boolean, required: false),
                    .init(name: "fleetVersion", summary: "Website release version for the read-only fleet check. Requires fleetTargets.", valueType: .string, required: false),
                    .init(name: "fleetTargets", summary: "Comma-separated fleet target IDs. Requires fleetVersion.", valueType: .string, required: false),
                    .init(name: "clear", summary: "Withdraw the active agent's question. Takes no question, approval, or fleet checks.", valueType: .boolean, required: false),
                ]
            )
        case .taskAnswer:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Send a signed Approve or Decline for the exact open question. The user must first grant the approved HMAC webhook permission for this task, release version and fleet.",
                selectors: [],
                parameters: [
                    .taskID(required: true),
                    .init(name: "questionID", summary: "The open approval question's UUID from task.get.", valueType: .string, required: true),
                    .init(name: "decision", summary: "approve or decline.", valueType: .string, required: true),
                    .init(name: "webhookID", summary: "The granted webhook's UUID.", valueType: .string, required: true),
                    .init(name: "signature", summary: "Hex HMAC-SHA256 for this answer. Read it from stdin.", valueType: .string, required: true),
                ]
            )
        case .taskWaiting:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Mark that a task waits on something outside Toastty, such as an email reply or a date, or clear that mark. The task rests in Idle with a clock and the reason, and a task with child tasks does not finish through them while the mark is set. The mark stays across turns until the agent clears or replaces it, or marks the task ready for review. At wakeAt, Toastty sends the task's agent one line to go on, and the mark clears when that turn starts. Without taskID, a task's agent marks its own task.",
                selectors: [],
                parameters: [
                    .taskID(required: false),
                    .init(name: "on", summary: "What the task waits for, in a few words; the task's row shows it. Required unless clear is true.", valueType: .string, required: false),
                    .init(name: "wakeAt", summary: "When Toastty sends the agent its wake line, as an ISO 8601 time in the future, such as 2026-12-01T17:00:00Z.", valueType: .string, required: false),
                    .init(name: "clear", summary: "Remove the mark: the task no longer waits.", valueType: .boolean, required: false),
                ]
            )
        case .taskProductionDown:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Mark that a production service that a task changed or uses is down, or clear that mark. While it is set, the task is critical: task.get, task.list, the coordinator's wake digest, webhook events and the paired iPhone report critical {reason: productionDown, service, since} next to the stage, which does not change, and the Mac and the iPhone show the task first, in red. Setting it wakes the coordinator. The task's own agent may set or clear it on its task, and the coordinator on any task; a caller outside every agent session, such as the user at a terminal, may only clear it. Setting it again for the same service keeps its since time. It clears when the task is Done or archived. Without taskID, a task's agent marks its own task.",
                selectors: [],
                parameters: [
                    .taskID(required: false),
                    .init(name: "service", summary: "The service that is down, such as its address; one line of at most 120 characters. Required unless clear is true.", valueType: .string, required: false),
                    .init(name: "clear", summary: "Remove the mark: the service is up again.", valueType: .boolean, required: false),
                ]
            )
        case .taskMarkDone:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Finish a task without a merge. Its task space gets the done mark too; new work there clears that mark again.",
                selectors: [],
                parameters: [.taskID(required: true)]
            )
        case .taskArchive:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Close a task without merging. Checks first and refuses with the reason: unsaved documents, a merge under way, uncommitted changes without discardChanges, or a detached worktree whose commit is on no remote branch or tag without deleteUnpushedCommits. Then, in the background and each step saved: closes the pull request only with closePullRequest, closes the task space, removes the worktree, and deletes the local branch when the remote has all its commits (or with deleteUnpushedCommits). The remote branch stays. Running it again continues a stopped archive. With dryRun, changes nothing and returns summary, the lines that say what the archive would close, remove and keep, and refusal, the reason it would refuse, or null.",
                selectors: [],
                parameters: [
                    .taskID(required: true),
                    .init(name: "closePullRequest", summary: "true also closes the task's pull request on GitHub.", valueType: .boolean, required: false),
                    .init(name: "deleteUnpushedCommits", summary: "true deletes the local branch, or a detached worktree, even with commits no remote has.", valueType: .boolean, required: false),
                    .init(name: "discardChanges", summary: "true removes the worktree even with uncommitted changes.", valueType: .boolean, required: false),
                    .init(name: "dryRun", summary: "true only reports what the archive would do, with the other options.", valueType: .boolean, required: false),
                ]
            )
        case .taskRelease:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Start a release task for a project that tasks.toml gives a release_skill or a release_prompt. Toastty fetches the remote's default branch and starts the agent in a detached worktree at that commit. [defaults] fills missing agent settings. The release agent confirms completion with task.release-complete. Uses the given workspace's project, or the calling agent's.",
                selectors: [.windowID, .workspaceID],
                parameters: [
                    .taskAgent(required: false),
                    .taskModel(required: false),
                    .taskEffort(required: false),
                ]
            )
        case .taskReleaseComplete:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Confirm the calling agent's release after all approved lanes and checks finish. Verifies each remote tag and the merge commits of the tasks it shipped. Toastty finishes and cleans up the release after its agent and background work stop.",
                selectors: [],
                parameters: [.init(name: "report", summary: "JSON text with a tags array. Each entry has a tag name and taskIDs array.", valueType: .string, required: true)]
            )
        case .taskAdopt:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Give a task space without a task record one, so Toastty tracks it as a task: its stage, its pull request, and its Done history after it closes. Targets the calling agent's own workspace when no workspace is given; a top-level workspace is rejected. Returns the existing task when it has one.",
                selectors: [.windowID, .workspaceID]
            )
        case .webhookAdd:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Register an HTTPS address that receives task events: a POST with a small JSON body when a task needs the user, merges, finishes, or is archived or deleted. The webhook waits for the user's approval in the Tasks view and receives nothing until then; no command can approve it. Each event includes the task's ID, title, project root, external reference, stage, the question an agent asked, the pull request URL and mergedAt, never the agent's reply or attachments. auth is bearer (Authorization: Bearer <secret>), header:<Name> (<Name>: <secret>), hmac (Toastty-Signature: t=<unix>,v1=<hex HMAC-SHA256(secret, \"<t>.<body>\")>), or none for 127.0.0.1 and localhost only. The secret is kept in the Keychain and never returned. Without a secret, the user enters it in the approval sheet; pass secretHint to tell them where to find it. Refused for workspace-scoped sessions.",
                selectors: [],
                parameters: [
                    .webhookName(required: true), .webhookURL(required: true), .webhookEvents(required: false),
                    .webhookRoots(required: false), .webhookExternalRefPrefix(required: false), .webhookAuth(required: false),
                    .webhookSecret(required: false), .webhookSecretHint(required: false),
                ]
            )
        case .webhookSet:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Change a webhook from webhook.add. A change to its URL, events, filters or auth sends it back to the user for approval. A new secret alone keeps the approval and resumes a webhook that stopped after HTTP 401, 403 or 410. An empty externalRefPrefix or secretHint clears it.",
                selectors: [],
                parameters: [
                    .webhookName(required: true), .webhookURL(required: false), .webhookEvents(required: false),
                    .webhookRoots(required: false), .webhookExternalRefPrefix(required: false), .webhookAuth(required: false),
                    .webhookSecret(required: false), .webhookSecretHint(required: false),
                ]
            )
        case .webhookRemove:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Remove a webhook, its Keychain secret, and its unsent events.",
                selectors: [],
                parameters: [.webhookName(required: true)]
            )
        case .webhookTest:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Send an approved webhook a task.test event now and return the HTTP status, or the class of failure.",
                selectors: [],
                parameters: [.webhookName(required: true)]
            )
        case .windowTasksShow:
            return .init(id: rawValue, kind: .action, summary: "Show the Tasks view over a window's workspace. Selecting a workspace leaves it.", selectors: [.windowID])
        case .windowTasksHide:
            return .init(id: rawValue, kind: .action, summary: "Hide a window's Tasks view.", selectors: [.windowID])
        case .windowSidebarSetSegment:
            return .init(
                id: rawValue,
                kind: .action,
                summary: "Show every project card in a window's sidebar (segment=all), or only the rows that need the user (segment=needsYou).",
                selectors: [.windowID],
                parameters: [.init(
                    name: "segment",
                    summary: "all or needsYou. The older names projects and status also work.",
                    valueType: .string,
                    required: true,
                    allowedValues: SidebarSegment.allCases.map(\.rawValue)
                )]
            )
        }
    }

    private func terminalSplitDescriptor(summary: String, withProfile: Bool = false) -> AppControlCommandDescriptor {
        .init(
            id: rawValue,
            kind: .action,
            summary: summary + " Uses panelID as the source, or the target tab's focused slot. Managed callers default to their own workspace and tab. Returns workspaceID, tabID and panelID.",
            selectors: [.windowID, .workspaceID, .panelID],
            parameters: [.tabID(required: false), .terminalCreationActivation(required: false)] +
                (withProfile ? [.profileID(required: true)] : [])
        )
    }
}

enum AppControlQueryID: String, CaseIterable, Sendable {
    case annotationKeys = "annotation.keys"
    case workspaceList = "workspace.list"
    case workspaceSnapshot = "workspace.snapshot"
    case terminalState = "terminal.state"
    case terminalVisibleText = "terminal.visible-text"
    case panelLocalDocumentState = "panel.local-document.state"
    case panelBrowserState = "panel.browser.state"
    case panelScratchpadLookup = "panel.scratchpad.lookup"
    case panelScratchpadList = "panel.scratchpad.list"
    case panelScratchpadState = "panel.scratchpad.state"
    case agentProfileState = "agent.profile.state"
    case taskGet = "task.get"
    case taskList = "task.list"
    case taskWorkspaceChoices = "task.workspace-choices"
    case taskWatches = "task.watches"
    case coordinatorGet = "coordinator.get"
    case coordinatorReplies = "coordinator.replies"
    case webhookList = "webhook.list"
    #if os(Linux)
    case workspaceOverview = "workspace.overview"
    case workspaceScratchpadList = "workspace.scratchpad.list"
    case workspaceTaskContext = "workspace.task-context"
    #endif

    static func resolve(_ rawValue: String) -> Self? {
        if let query = Self(rawValue: rawValue) {
            return query
        }
        return allCases.first { $0.aliases.contains(rawValue) }
    }

    var aliases: [String] {
        switch self {
        case .panelLocalDocumentState:
            return ["panel.markdown.state"]
        case .panelScratchpadState:
            return ["panel.scratchpadState"]
        case .panelScratchpadLookup:
            return ["panel.scratchpadLookup"]
        default:
            return []
        }
    }

    var descriptor: AppControlCommandDescriptor {
        switch self {
        #if os(Linux)
        case .workspaceOverview:
            return .init(
                id: rawValue,
                kind: .query,
                summary: "Return a top-level workspace's page (Linux): title, projectRoot, synopsis (text; source: agent when an agent wrote it, building while the agent Toastty runs for a workspace without one writes it, or toastty when Toastty made it from the tasks; updatedAt), task counts, the latest tasks with what each did (the agent's last reply, kept after its session ends, else the request), every task's ID, title and stage, and the kept Scratchpads. A task space means its top-level workspace; a managed caller defaults to its own.",
                selectors: [.windowID, .workspaceID]
            )
        case .workspaceScratchpadList:
            return .init(
                id: rawValue,
                kind: .query,
                summary: "List a top-level workspace's kept Scratchpads, newest first (Linux): documentID, title, purpose, revision, updatedAt, keptAt, keptBy, linked (whether changes to the source still copy over) and the source task. Read one with workspace.scratchpad.export. A task space means its top-level workspace; a managed caller defaults to its own.",
                selectors: [.windowID, .workspaceID]
            )
        case .workspaceTaskContext:
            return .init(
                id: rawValue,
                kind: .query,
                summary: "Return a task's saved context (Linux): the text its agent wrote with workspace.task-context.set (null when none), when and by which session, and continuation, the file Continue as New Task attaches to a new task (fileName, text, hasWrittenContext). Without taskID, a task's agent reads its own task's.",
                selectors: [],
                parameters: [.taskID(required: false)]
            )
        #endif
        case .annotationKeys:
            return .init(
                id: rawValue,
                kind: .query,
                summary: "Return runtime-global workspace annotation keys previously registered in this Toastty instance.",
                selectors: []
            )
        case .workspaceList:
            return .init(
                id: rawValue,
                kind: .query,
                summary: "List workspaces in window order with titles, annotations, done marks, terminal working directories, active agent sessions, busy terminal and unsaved document counts, without selecting or focusing anything. Workspace-scoped callers see only workspaces in their scope.",
                selectors: [.windowID]
            )
        case .workspaceSnapshot:
            return .init(id: rawValue, kind: .query, summary: "Return workspace structure, task space links, done mark, and tab metadata without selecting the workspace or changing focus. Panel details cover its selected tab.", selectors: [.windowID, .workspaceID])
        case .terminalState:
            return .init(id: rawValue, kind: .query, summary: "Return terminal state metadata.", selectors: [.windowID, .workspaceID, .panelID])
        case .terminalVisibleText:
            return .init(
                id: rawValue,
                kind: .query,
                summary: "Return the text in a terminal panel, including another terminal in the same workspace. Reads by other sessions are shown to the user and can be denied per panel.",
                selectors: [.windowID, .workspaceID, .panelID],
                parameters: [.contains(required: false), .tail(required: false), .includeScrollback(required: false)]
            )
        case .panelLocalDocumentState:
            return .init(id: rawValue, kind: .query, summary: "Return local-document panel state.", selectors: [.windowID, .workspaceID, .panelID], aliases: aliases)
        case .panelBrowserState:
            return .init(id: rawValue, kind: .query, summary: "Return browser navigation status and host attachment state without selecting or focusing the panel. May create its runtime and start loading in the background; host ready is not navigation success.", selectors: [.windowID, .workspaceID, .panelID])
        case .panelScratchpadLookup:
            return .init(
                id: rawValue,
                kind: .query,
                summary: "Return metadata for a bound Scratchpad by documentID, or the session default, without exporting content.",
                selectors: [],
                parameters: [.sessionID(required: true), .scratchpadDocumentID(required: false)],
                aliases: aliases
            )
        case .panelScratchpadList:
            return .init(
                id: rawValue, kind: .query,
                summary: "List an active session's bound open Scratchpads with titles, purposes, revisions and default status without changing selection or focus.",
                selectors: [], parameters: [.sessionID(required: true)]
            )
        case .panelScratchpadState:
            return .init(id: rawValue, kind: .query, summary: "Return Scratchpad panel state.", selectors: [.windowID, .workspaceID, .panelID], aliases: aliases)
        case .agentProfileState:
            return .init(
                id: rawValue,
                kind: .query,
                summary: "Return the executable an agent profile would run, resolved in the launch environment and skipping Toastty's command shims. Launches no agent and starts no shell; omits the profile's arguments.",
                selectors: [],
                parameters: [.profileID(required: true)]
            )
        case .taskGet:
            return .init(
                id: rawValue,
                kind: .query,
                summary: "Return one task: its text, title, chosen workspace, agent, model, effort and first prompt, setup state (needsWorkspace with a reason, settingUp, setupFailed with a reason, or started), task space, agentState (notRunning, busy, waiting, idle or error, with the session, when it entered that state, interruptedAtQuit when a quit or a crash cut off its turn, and lastOutputAt), stage with changedAt, lastUserInputAt, cleanup (kind, stepsDone, problem, finishedAt, and taskSpaceClosesAt while a merged task space waits for its cleanup), temporaryDirectory (the folder for the task's temporary files, which Toastty removes when the task ends: Done or Archived with its task space closed), temporaryFiles (removed, kept with path, reason and detail, and lastPassAt, once Toastty looked at an ended task's temporary folders), pullRequest (GitHub's last answer: state, isDraft, mergeStateStatus, checks and checksPendingSince), queuedMessages (the messages from task.send with queue that wait for the agent's next open prompt, and those that left the queue in the last 24 hours: messageID, from, queuedAt, state queued, sent, sentUnconfirmed or dropped, at, sessionID and reason, and promptWait while it waits: since, hold, typedAt and reason, as mergePromptWait), merge (waitingForPrompt, checking, merging, waitingForChecks or cleaningUp while a merge is under way), mergePromptWait (while a Merge's prompt waits for the agent: since, hold, typedAt and reason), mergeFailure (why the last merge stopped: at, reason, cause refused, error, acceptanceEnded or notDelivered), and lastReply: the agent's latest message from its transcript, cut at 16 KB. Without taskID, a task's agent gets its own task.",
                selectors: [],
                parameters: [.taskID(required: false)]
            )
        case .taskList:
            return .init(
                id: rawValue,
                kind: .query,
                summary: "List tasks, oldest first, in the task.get shape without lastReply unless includeReply=true. Every answer has a cursor; with changedSince set to an earlier cursor, only tasks whose record, stage, agentState or pullRequest changed since are listed (a change of only lastOutputAt or lastUserInputAt does not count), deleted task IDs are in deletedTaskIDs, and reset=true means the cursor was from an earlier launch, so every task is listed. A workspace-scoped session sees only tasks it created or whose workspace or task space is in its scope.",
                selectors: [],
                parameters: [
                    .taskChangedSince(required: false),
                    .taskIncludeReply(required: false),
                    .init(name: "parent", summary: "List only the tasks this task started.", valueType: .uuid, required: false),
                ]
            )
        case .taskWorkspaceChoices:
            return .init(
                id: rawValue,
                kind: .query,
                summary: "The workspaces a task can be placed in with task.set-workspace: the open top-level workspaces, each with its synopsis when it has one (Linux: what the workspace is for and its recent work, to match a task against), then recently closed ones whose project is not open. With name, also the project directories whose folder name or workspace title matches it, ignoring case, -, _, . and spaces, under matches, each with its source: open, recent, config (a tasks.toml root) or history (a task's project), which the user has worked in, or sibling, a git repository in the same parent directory as one of those that Toastty never opened. A workspace-scoped session sees only open workspaces in its scope.",
                selectors: [],
                parameters: [
                    .taskID(required: false),
                    .init(name: "name", summary: "A project name to look up, such as the one the user gave.", valueType: .string, required: false),
                ]
            )
        case .taskWatches:
            return .init(
                id: rawValue,
                kind: .query,
                summary: "List watches from task.watch: pending ones, and fired ones for a while after they fire, with the reason and whether the message was delivered. Filter by watchID, by the watched taskID, or by notifyTaskID.",
                selectors: [],
                parameters: [.taskWatchID(required: false), .taskID(required: false), .taskNotifyTaskID(required: false)]
            )
        case .coordinatorGet:
            return .init(
                id: rawValue,
                kind: .query,
                summary: "Return the coordinator: exists, and when it does its windowID, workspaceID, the panelID of its terminal, agentState (notRunning, starting or running), the agent session's sessionID, agent and status while one runs, startFailure after a start that did not work, queuedCount for messages from coordinator.send that wait, and hold, the reason the first one waits. wake describes what Toastty will type on its own: pendingTaskCount, the tasks whose stage changes or alerts wait for the next digest, also a change that wakes nothing on its own, such as a task that started running or is Done, or an alert that cleared; nextWakeAt, the time that coordinator.wake set for the next timer wake (null when no time is set, and then no timer runs); lastWakeAt, when Toastty last typed a digest, or when it started to follow tasks for this coordinator; and watchedTaskIDs and watchedProjectRoots, what coordinator.watch watches. openQuestion, while the agent shows a question card that coordinator.answer-question can answer (one card, one question): its card ID, header, question and the labels of its options. policyPath, also when exists is false: the path of policy.md in this Toastty instance's coordinator folder, which a task reads for the Agents section; null when that file does not exist.",
                selectors: []
            )
        case .coordinatorReplies:
            return .init(
                id: rawValue,
                kind: .query,
                summary: "Return the coordinator's replies to messages from coordinator.send, oldest first: each with id, messageID, from (the sender's own name, or null), text and repliedAt. With messageID, only the replies to that message. With since, a cursor from an earlier answer, only newer replies. Every answer has a cursor. truncated is true when replies after since are no longer kept, or since is from a store that no longer exists; the answer then has every kept reply. Toastty keeps replies for 7 days, up to 500. Any caller that may run coordinator.send may read them; a workspace-scoped session cannot unless the coordinator's workspace is in its scope.",
                selectors: [],
                parameters: [
                    .init(name: "messageID", summary: "Only the replies to this message.", valueType: .string, required: false),
                    .init(name: "since", summary: "A cursor from an earlier coordinator.replies answer.", valueType: .string, required: false),
                ]
            )
        case .webhookList:
            return .init(
                id: rawValue,
                kind: .query,
                summary: "List task webhooks with their status (pendingApproval, approved, disabled), shortened URL, events, filters, auth mode and last delivery. Never returns a secret or the full URL path. With name, only that webhook.",
                selectors: [],
                parameters: [.webhookName(required: false)]
            )
        }
    }
}

private extension AppControlParameterDescriptor {
    static func workspaceParent(required: Bool) -> Self {
        .init(
            name: "parent",
            summary: "Workspace ID to nest under as a task space, or none for a top-level workspace. Sidebar shows task spaces in a Task Spaces group inside the parent card.",
            valueType: .string,
            required: required
        )
    }

    static func activate(required: Bool) -> Self {
        .init(
            name: "activate",
            summary: "Select the new workspace immediately. Defaults to true.",
            valueType: .boolean,
            required: required
        )
    }

    static func terminalCreationActivation(required: Bool) -> Self {
        .init(
            name: "activate",
            summary: "Select the new tab or focus the new panel within the target workspace. Defaults to true. false preserves tab selection and panel focus. Does not select a different workspace or window.",
            valueType: .boolean,
            required: required
        )
    }

    static func amount(required: Bool) -> Self {
        .init(name: "amount", summary: "Positive resize amount.", valueType: .integer, required: required)
    }

    static func annotationKey(required: Bool) -> Self {
        .init(
            name: "key",
            summary: "Stable semantic identity such as linear, github-pr, github-issue, or git-branch. The same key updates one workspace chip and keeps one claimed color across workspaces. Uses 1-32 ASCII letters, digits, '.', '_', or '-'; lowercased on write.",
            valueType: .string,
            required: required
        )
    }

    static func annotationText(required: Bool) -> Self {
        .init(
            name: "text",
            summary: "Chip text, up to 80 characters, no control or bidi characters.",
            valueType: .string,
            required: required
        )
    }

    static func annotationURL(required: Bool) -> Self {
        .init(
            name: "url",
            summary: "Optional absolute http or https link opened when the chip is clicked.",
            valueType: .string,
            required: required
        )
    }

    static func annotationColor(required: Bool) -> Self {
        .init(
            name: "color",
            summary: "First-use global color for this key. Locked while any annotation with the key exists; omit for an automatic claim.",
            valueType: .string,
            required: required,
            allowedValues: AnnotationColorToken.NamedColor.allCases.map(\.rawValue) + ["#RRGGBB"]
        )
    }

    static func annotationPrimary(required: Bool) -> Self {
        .init(
            name: "primary",
            summary: "true makes this the workspace's one primary annotation, replacing any other; false removes that role from this key; omit to leave it unchanged. A task space's row in its parent's Task Spaces group shows its primary annotation, or its github-pr annotation when none is primary; the row truncates long text, so keep primary text short, such as PR #1234 or ENG-512. Use PR #<number> for all pull request chips, including primary annotations.",
            valueType: .boolean,
            required: required
        )
    }

    static func allowUnavailable(required: Bool) -> Self {
        .init(name: "allowUnavailable", summary: "Return availability metadata instead of failing when a terminal surface is unavailable.", valueType: .boolean, required: required)
    }

    static func expectedSessionID(required: Bool) -> Self {
        .init(name: "expectedSessionID", summary: "Only deliver when the target panel still hosts this active managed session.", valueType: .string, required: required)
    }

    static func contains(required: Bool) -> Self {
        .init(name: "contains", summary: "Substring to test against visible terminal text.", valueType: .string, required: required)
    }

    static func tail(required: Bool) -> Self {
        .init(name: "tail", summary: "Return only the last N lines.", valueType: .integer, required: required)
    }

    static func includeScrollback(required: Bool) -> Self {
        .init(name: "includeScrollback", summary: "Include scrollback above the viewport, not just the visible screen.", valueType: .boolean, required: required)
    }

    static func cwd(required: Bool) -> Self {
        .init(name: "cwd", summary: "Base directory for relative file paths or agent launches.", valueType: .string, required: required)
    }

    static func environment(required: Bool) -> Self {
        .init(
            name: "env.NAME",
            summary: "Environment variable for agent.launch. Repeat with env.KEY=value.",
            valueType: .string,
            required: required,
            repeatable: true
        )
    }

    static func filePath(required: Bool) -> Self {
        .init(name: "filePath", summary: "Local file path to open.", valueType: .string, required: required)
    }

    static func filePath(summary: String, required: Bool) -> Self {
        .init(name: "filePath", summary: summary, valueType: .string, required: required)
    }

    static func focusUnreadSessionPanel(required: Bool) -> Self {
        .init(
            name: "focusUnreadSessionPanel",
            summary: "Also focus the newest unread managed-session panel visible in the selected workspace tab. Defaults to false.",
            valueType: .boolean,
            required: required
        )
    }

    static func content(required: Bool) -> Self {
        .init(name: "content", summary: "Inline content payload. Use filePath for non-trivial HTML.", valueType: .string, required: required)
    }

    static func patch(required: Bool) -> Self {
        .init(name: "patch", summary: "Scratchpad patch JSON. Use --stdin patch for non-trivial patches.", valueType: .string, required: required)
    }

    static func expectedRevision(required: Bool) -> Self {
        .init(name: "expectedRevision", summary: "Reject the write unless the current document revision matches this value.", valueType: .integer, required: required)
    }

    static func scratchpadDocumentID(required: Bool) -> Self {
        .init(name: "documentID", summary: "Stable UUID of an open Scratchpad bound to sessionID in the same workspace tab.", valueType: .uuid, required: required)
    }

    static func scratchpadPurpose(required: Bool) -> Self {
        .init(name: "purpose", summary: "Optional description of what this Scratchpad is for, up to 1024 characters. Empty clears it; omission preserves it.", valueType: .string, required: required)
    }

    static func scratchpadCreatePolicy(required: Bool) -> Self {
        .init(
            name: "createPolicy",
            summary: "reuse updates the default; additional creates another binding without changing the default; new replaces only the default binding. Defaults to reuse.",
            valueType: .string,
            required: required,
            allowedValues: ScratchpadPanelCreatePolicy.allCases.map(\.rawValue)
        )
    }

    static func taskText(required: Bool) -> Self {
        .init(name: "text", summary: "The task, as written. The agent receives it unchanged. Required unless prompt is given.", valueType: .string, required: required)
    }

    static func taskFiles(required: Bool) -> Self {
        .init(name: "files", summary: "Absolute path of a file to attach; Toastty keeps a copy. Repeat for more files.", valueType: .string, required: required, repeatable: true)
    }

    static func taskClientRequestID(required: Bool) -> Self {
        .init(name: "clientRequestID", summary: "The caller's key for this request. A repeat with the same key returns the first task.", valueType: .string, required: required)
    }

    static func taskTitle(required: Bool) -> Self {
        .init(name: "title", summary: "One-line title. Defaults to the first line of the text.", valueType: .string, required: required)
    }

    static func taskSlug(required: Bool) -> Self {
        .init(name: "slug", summary: "Lowercase words joined by hyphens; names the task space. Defaults to one made from the title.", valueType: .string, required: required)
    }

    static func taskWorkspace(required: Bool) -> Self {
        .init(name: "workspace", summary: "Workspace ID the task belongs to. A subspace means its parent. Defaults to the calling agent's workspace.", valueType: .uuid, required: required)
    }

    static func taskAgent(required: Bool) -> Self {
        .init(name: "agent", summary: "Agent profile ID from agents.toml.", valueType: .string, required: required)
    }

    static func taskModel(required: Bool) -> Self {
        .init(name: "model", summary: "Model for the agent.", valueType: .string, required: required)
    }

    static func taskEffort(required: Bool) -> Self {
        .init(name: "effort", summary: "Reasoning effort for the agent.", valueType: .string, required: required)
    }

    static func taskRecentWorkspace(required: Bool) -> Self {
        .init(name: "recentWorkspace", summary: "ID of a recently closed workspace from task.workspace-choices. Toastty opens it again.", valueType: .uuid, required: required)
    }

    static func taskRootDirectory(required: Bool) -> Self {
        .init(name: "rootDirectory", summary: "A project directory that is not open. Toastty opens a workspace there.", valueType: .string, required: required)
    }

    static func taskPrompt(required: Bool) -> Self {
        .init(name: "prompt", summary: "First prompt, sent before the task text.", valueType: .string, required: required)
    }

    static func taskStartWork(required: Bool) -> Self {
        .init(name: "startWork", summary: "true makes a git worktree during setup and starts the agent there.", valueType: .boolean, required: required)
    }

    static func taskBase(required: Bool) -> Self {
        .init(name: "base", summary: "Branch on the remote, fetched now, or local commit the worktree starts from. Defaults to the remote's default branch.", valueType: .string, required: required)
    }

    static func taskBranchPrefix(required: Bool) -> Self {
        .init(name: "branchPrefix", summary: "First part of the worktree's branch name, before /<slug>. Defaults to the workspace's branch_prefix in tasks.toml, else task.", valueType: .string, required: required)
    }

    static func taskFork(required: Bool) -> Self {
        .init(name: "fork", summary: "true starts the agent as a fork of the calling Claude Code or Codex session's conversation, after the caller's current turn ends. It uses the caller's agent; model and effort default to the caller's task's. The caller keeps running.", valueType: .boolean, required: required)
    }

    static func taskMessage(required: Bool) -> Self {
        .init(name: "text", summary: "The message for the agent.", valueType: .string, required: required)
    }

    static func senderName(required: Bool) -> Self {
        .init(
            name: "from",
            summary: "The caller's own name, such as Grok Bot, for the first line when the caller runs in no Toastty session. Toastty does not check it. A caller in a Toastty session is named by that session instead.",
            valueType: .string,
            required: required
        )
    }

    static func taskSteer(required: Bool) -> Self {
        .init(
            name: "steer",
            summary: "Accepted for older callers. It is the default: the message goes to the agent's open prompt or into its running turn, or waits for its next open prompt. Not with queue.",
            valueType: .boolean,
            required: required
        )
    }

    static func taskQueue(required: Bool) -> Self {
        .init(
            name: "queue",
            summary: "true saves the message on the task and types it at the agent's next open prompt, never into a running turn. Not with steer.",
            valueType: .boolean,
            required: required
        )
    }

    static func taskWatchCondition(required: Bool) -> Self {
        .init(
            name: "until",
            summary: "What to wait for: idle, waiting, or a stage.",
            valueType: .string,
            required: required,
            allowedValues: TaskWatchCondition.allCases.map(\.rawValue)
        )
    }

    static func taskNotifyTaskID(required: Bool) -> Self {
        .init(name: "notifyTaskID", summary: "Task whose agent gets the message.", valueType: .uuid, required: required)
    }

    static func taskWatchWait(required: Bool) -> Self {
        .init(name: "wait", summary: "true keeps the watch in memory for polling instead of notifying a task.", valueType: .boolean, required: required)
    }

    static func taskWatchID(required: Bool) -> Self {
        .init(name: "watchID", summary: "Watch ID from task.watch.", valueType: .uuid, required: required)
    }

    static func taskChangedSince(required: Bool) -> Self {
        .init(name: "changedSince", summary: "Cursor from an earlier task.list.", valueType: .string, required: required)
    }

    static func taskIncludeReply(required: Bool) -> Self {
        .init(name: "includeReply", summary: "true adds each task's lastReply.", valueType: .boolean, required: required)
    }

    static func taskHead(required: Bool) -> Self {
        .init(name: "head", summary: "The commit the merge checks ran on; the merge is refused if the checkout moved.", valueType: .string, required: required)
    }

    static func webhookName(required: Bool) -> Self {
        .init(name: "name", summary: "The webhook's name: lowercase letters, digits, - and _.", valueType: .string, required: required)
    }

    static func webhookURL(required: Bool) -> Self {
        .init(name: "url", summary: "An https:// URL; http:// only for 127.0.0.1 and localhost.", valueType: .string, required: required)
    }

    static func webhookEvents(required: Bool) -> Self {
        .init(
            name: "events",
            summary: "Events to send. Defaults to needs_you, merged, done, archived, deleted. critical adds a task.critical event each time a task's critical level (a production-down mark) turns on or clears. coordinator_reply adds an event each time the coordinator replies to a message from coordinator.send; it needs at least one task event with it.",
            valueType: .string,
            required: required,
            repeatable: true,
            allowedValues: TaskWebhookEventType.allCases.map(\.rawValue) + [TaskWebhook.coordinatorReplyEventName]
        )
    }

    static func webhookRoots(required: Bool) -> Self {
        .init(name: "roots", summary: "Only tasks under these project roots. Defaults to every root.", valueType: .string, required: required, repeatable: true)
    }

    static func webhookExternalRefPrefix(required: Bool) -> Self {
        .init(name: "externalRefPrefix", summary: "Only tasks whose externalRef ID starts with this.", valueType: .string, required: required)
    }

    static func webhookAuth(required: Bool) -> Self {
        .init(name: "auth", summary: "bearer, header:<Name>, hmac (default), or none (loopback only).", valueType: .string, required: required)
    }

    static func webhookSecret(required: Bool) -> Self {
        .init(name: "secret", summary: "The shared secret or sender key, 16 to 4096 printable ASCII bytes. Kept in the Keychain.", valueType: .string, required: required)
    }

    static func webhookSecretHint(required: Bool) -> Self {
        .init(name: "secretHint", summary: "Where the user finds the key, shown under the key field of the approval sheet, such as the receiving service's menu path and settings URL. One line, at most 300 characters. Not part of the approval.", valueType: .string, required: required)
    }

    static func taskID(required: Bool) -> Self {
        .init(name: "taskID", summary: "Task ID from task.create or task.list.", valueType: .uuid, required: required)
    }

    static func files(required: Bool) -> Self {
        .init(name: "files", summary: "Image file path. Repeat to provide multiple paths.", valueType: .string, required: required, repeatable: true)
    }

    static func initialPrompt(required: Bool) -> Self {
        .init(name: "initialPrompt", summary: "Initial prompt passed to supported agent profiles at launch.", valueType: .string, required: required)
    }

    static func initialCommands(required: Bool) -> Self {
        .init(
            name: "initialCommands",
            summary: "Shell command to run after cwd setup and before the agent command. Repeat to provide multiple commands.",
            valueType: .string,
            required: required,
            repeatable: true
        )
    }

    static func model(required: Bool) -> Self {
        .init(
            name: "model",
            summary: "Action-local provider model selection. Provider CLI validates the delivered value.",
            valueType: .string,
            required: required,
            supportedProfileIDs: AgentLaunchArgumentOverrideAdapter.modelSupportedAgents.map(\.rawValue)
        )
    }

    static func forkFromSessionID(required: Bool) -> Self {
        .init(name: "forkFromSessionID", summary: "Fork the confirmed native conversation of an active Toastty managed session. Requires an explicit cwd and access to the source workspace. Claude requires CLI 2.1.257 or later.", valueType: .string, required: required, supportedProfileIDs: ["codex", "claude"])
    }

    static func additionalDirectories(required: Bool) -> Self {
        .init(name: "additionalDirectories", summary: "Existing absolute directory to grant the provider access to. Repeat for multiple directories.", valueType: .string, required: required, repeatable: true, supportedProfileIDs: ["codex", "claude"])
    }

    static func reasoningEffort(required: Bool) -> Self {
        .init(
            name: "reasoningEffort",
            summary: "Action-local provider reasoning selection. Provider CLI validates the delivered value.",
            valueType: .string,
            required: required,
            supportedProfileIDs: AgentLaunchArgumentOverrideAdapter.reasoningEffortSupportedAgents.map(\.rawValue)
        )
    }

    static func index(summary: String, required: Bool) -> Self {
        .init(name: "index", summary: summary, valueType: .integer, required: required)
    }

    static func panelID(required: Bool) -> Self {
        .init(name: "panelID", summary: "Panel UUID.", valueType: .uuid, required: required)
    }

    static func placement(required: Bool) -> Self {
        .init(name: "placement", summary: "Panel placement strategy.", valueType: .string, required: required, allowedValues: ["rightPanel", "newTab", "splitRight", "rootRight"])
    }

    static func profileID(required: Bool) -> Self {
        .init(name: "profileID", summary: "Agent or terminal profile ID.", valueType: .string, required: required)
    }

    static func query(required: Bool) -> Self {
        .init(name: "query", summary: "Find query. Use an empty string to clear the current query while keeping find visible.", valueType: .string, required: required)
    }

    static func submit(required: Bool) -> Self {
        .init(name: "submit", summary: "Submit the text after sending it.", valueType: .boolean, required: required)
    }

    static func sessionID(required: Bool) -> Self {
        .init(name: "sessionID", summary: "Active managed session ID.", valueType: .string, required: required)
    }

    static func tabID(required: Bool) -> Self {
        .init(name: "tabID", summary: "Workspace tab UUID.", valueType: .uuid, required: required)
    }

    static func text(required: Bool) -> Self {
        .init(name: "text", summary: "Text payload.", valueType: .string, required: required)
    }

    static func terminateRunningProcess(required: Bool) -> Self {
        .init(
            name: "terminateRunningProcess",
            summary: "Allow panel.close to terminate a running terminal process. Defaults to false and does not discard unsaved documents.",
            valueType: .boolean,
            required: required
        )
    }

    static func toIndex(summary: String, required: Bool) -> Self {
        .init(name: "toIndex", summary: summary, valueType: .integer, required: required)
    }

    static func title(required: Bool) -> Self {
        .init(name: "title", summary: "Title text.", valueType: .string, required: required)
    }

    static func url(required: Bool) -> Self {
        .init(name: "url", summary: "Initial browser URL.", valueType: .string, required: required)
    }
}
