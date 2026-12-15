import CoreState
import CryptoKit
import Foundation

struct AppControlActionOutcome {
    let didMutateState: Bool
    let result: [String: AutomationJSONValue]?
}

@MainActor
final class AppControlExecutor {
    private weak var store: AppStore?
    private let terminalRuntimeRegistry: TerminalRuntimeRegistry
    private let webPanelRuntimeRegistry: WebPanelRuntimeRegistry
    private let sessionRuntimeStore: SessionRuntimeStore
    private let focusedPanelCommandController: FocusedPanelCommandController
    private let agentLaunchService: AgentLaunchService
    private let annotationStyleStore: AnnotationStyleStore?
    private let inactiveAnnotationUsageCountsProvider: @MainActor () throws -> [String: Int]
    let taskCoordinator: TaskCoordinator?
    private let reloadConfigurationAction: (@MainActor () -> Void)?
    private let scratchpadDocumentStore: ScratchpadDocumentStore
    private var currentRequestContext: AutomationRequestContext?

    init(
        store: AppStore,
        terminalRuntimeRegistry: TerminalRuntimeRegistry,
        webPanelRuntimeRegistry: WebPanelRuntimeRegistry,
        sessionRuntimeStore: SessionRuntimeStore,
        focusedPanelCommandController: FocusedPanelCommandController,
        agentLaunchService: AgentLaunchService,
        annotationStyleStore: AnnotationStyleStore? = nil,
        inactiveAnnotationUsageCountsProvider: @escaping @MainActor () throws -> [String: Int] = { [:] },
        taskCoordinator: TaskCoordinator? = nil,
        reloadConfigurationAction: (@MainActor () -> Void)?,
        scratchpadDocumentStore: ScratchpadDocumentStore? = nil
    ) {
        self.store = store
        self.terminalRuntimeRegistry = terminalRuntimeRegistry
        self.webPanelRuntimeRegistry = webPanelRuntimeRegistry
        self.sessionRuntimeStore = sessionRuntimeStore
        self.focusedPanelCommandController = focusedPanelCommandController
        self.agentLaunchService = agentLaunchService
        self.annotationStyleStore = annotationStyleStore
        self.inactiveAnnotationUsageCountsProvider = inactiveAnnotationUsageCountsProvider
        self.taskCoordinator = taskCoordinator
        self.reloadConfigurationAction = reloadConfigurationAction
        self.scratchpadDocumentStore = scratchpadDocumentStore ?? webPanelRuntimeRegistry.scratchpadDocumentStore
    }

    func listActionDescriptors() -> [AppControlCommandDescriptor] {
        AppControlActionID.allCases.compactMap { action in
            if action == .configReload, reloadConfigurationAction == nil {
                return nil
            }
            if action.isTaskAction, taskCoordinator == nil {
                return nil
            }
            if action.isCoordinatorAction, coordinatorController == nil {
                return nil
            }
            #if os(Linux)
            if action.isWorkspaceOverviewAction, WorkspaceOverviewService.current == nil {
                return nil
            }
            #endif
            return action.descriptor
        }
    }

    func listQueryDescriptors() -> [AppControlCommandDescriptor] {
        AppControlQueryID.allCases.compactMap { query in
            if query.isTaskQuery, taskCoordinator == nil { return nil }
            if query == .coordinatorGet || query == .coordinatorReplies, coordinatorController == nil { return nil }
            #if os(Linux)
            if query.isWorkspaceOverviewQuery, WorkspaceOverviewService.current == nil { return nil }
            #endif
            return query.descriptor
        }
    }

    func runAction(
        id rawID: String,
        args: [String: AutomationJSONValue],
        context: AutomationRequestContext = AutomationRequestContext(callerSessionID: nil, commandName: "app_control.run_action")
    ) throws -> AppControlActionOutcome {
        try withRequestContext(context) {
        guard let action = AppControlActionID.resolve(rawID) else {
            throw AutomationSocketError.invalidPayload("unsupported action: \(rawID)")
        }
        try validateTabParameter(args, descriptor: action.descriptor)

        switch action {
        case .windowCreate:
            return .init(
                didMutateState: try requiredStore().createWindowFromCommand(preferredWindowID: try resolveOptionalWindowID(args: args)),
                result: nil
            )

        case .windowSidebarToggle:
            return .init(
                didMutateState: try requiredStore().send(.toggleSidebar(windowID: try resolveWindowID(args: args))),
                result: nil
            )

        case .workspaceCreate:
            let store = try requiredStore()
            let windowID = try resolveWindowID(args: args)
            // Resolve the parent before creating anything, so a bad request
            // cannot leave a workspace behind.
            let parentArgument = try parseParentArgument(args: args, required: false)
            let callerSession = callerManagedSession()
            let parentWorkspaceID: UUID?
            switch parentArgument {
            case .topLevel:
                parentWorkspaceID = nil
            case .workspace(let requestedID):
                guard let rootID = store.state.resolvedParentWorkspaceID(
                    forNewWorkspaceIn: windowID,
                    under: requestedID
                ) else {
                    throw AutomationSocketError.invalidPayload("parent must be a workspace in the target window")
                }
                try enforceWorkspaceAutomationAccess(requestedID)
                try enforceWorkspaceAutomationAccess(rootID)
                parentWorkspaceID = rootID
            case .omitted:
                // A managed caller's own workspace, when it is in this window.
                parentWorkspaceID = callerSession.flatMap { session in
                    store.state.resolvedParentWorkspaceID(forNewWorkspaceIn: windowID, under: session.workspaceID)
                }
            }
            let existingWorkspaceIDs = Set(store.state.window(id: windowID)?.workspaceIDs ?? [])
            let didMutateState = store.sendNavigation(
                .createWorkspace(
                    windowID: windowID,
                    title: normalizedOptionalText(args.stringValue("title")),
                    activate: args.boolValue("activate") ?? true
                )
            )
            guard didMutateState else {
                return .init(didMutateState: false, result: nil)
            }
            guard let updatedWindow = store.state.window(id: windowID),
                  let workspaceID = updatedWindow.workspaceIDs.last(where: { existingWorkspaceIDs.contains($0) == false }) else {
                throw AutomationSocketError.invalidPayload("workspace.create did not return a created workspace")
            }
            try bindWorkspaceToScopedCallerIfNeeded(workspaceID, operation: action.rawValue)
            if let parentWorkspaceID {
                _ = store.send(
                    .setWorkspaceParent(
                        workspaceID: workspaceID,
                        parentWorkspaceID: parentWorkspaceID,
                        spawningSessionID: callerSession?.sessionID
                    )
                )
            }
            return .init(
                didMutateState: true,
                result: [
                    "windowID": .string(windowID.uuidString),
                    "workspaceID": .string(workspaceID.uuidString),
                    "parentWorkspaceID": store.state.workspacesByID[workspaceID]?.parentWorkspaceID
                        .map { .string($0.uuidString) } ?? .null,
                ]
            )

        case .workspaceSelect:
            let selection = try resolveWorkspaceSelection(args: args)
            let targetWorkspaceID: UUID
            if let workspaceID = args.uuid("workspaceID") {
                targetWorkspaceID = workspaceID
            } else if let index = args.intValue("index") {
                guard index > 0 else {
                    throw AutomationSocketError.invalidPayload("index must be greater than zero")
                }
                guard index <= selection.window.workspaceIDs.count else {
                    throw AutomationSocketError.invalidPayload("index does not exist")
                }
                targetWorkspaceID = selection.window.workspaceIDs[index - 1]
            } else {
                throw AutomationSocketError.invalidPayload("workspaceID or index is required")
            }
            try enforceWorkspaceAutomationAccess(targetWorkspaceID)

            let focusUnreadSessionPanel = args.boolValue("focusUnreadSessionPanel") ?? false
            let store = try requiredStore()
            guard focusUnreadSessionPanel else {
                return .init(
                    didMutateState: store.sendNavigation(
                        .selectWorkspace(
                            windowID: selection.windowID,
                            workspaceID: targetWorkspaceID
                        )
                    ),
                    result: nil
                )
            }

            return .init(
                didMutateState: store.selectWorkspace(
                    windowID: selection.windowID,
                    workspaceID: targetWorkspaceID,
                    preferringUnreadSessionPanelIn: sessionRuntimeStore
                ),
                result: nil
            )

        case .workspaceMove:
            let windowID = try resolveWindowID(args: args)
            let store = try requiredStore()
            guard let window = store.state.window(id: windowID) else {
                throw AutomationSocketError.invalidPayload("windowID does not exist")
            }
            let fromIndex = try resolveRequiredIndex(
                name: "index",
                args: args,
                upperBound: window.workspaceIDs.count,
                missingMessage: "index is required"
            )
            let toIndex = try resolveRequiredIndex(
                name: "toIndex",
                args: args,
                upperBound: window.workspaceIDs.count,
                missingMessage: "toIndex is required"
            )
            try enforceWorkspaceAutomationAccess(window.workspaceIDs[fromIndex - 1])
            try enforceWorkspaceAutomationAccess(window.workspaceIDs[toIndex - 1])
            return .init(
                didMutateState: store.send(
                    .moveWorkspace(
                        windowID: windowID,
                        fromIndex: fromIndex - 1,
                        toIndex: toIndex - 1
                    )
                ),
                result: nil
            )

        case .workspaceRename:
            let title = try requireTextParameter("title", args: args)
            return .init(
                didMutateState: try requiredStore().send(.renameWorkspace(workspaceID: try resolveWorkspaceID(args: args), title: title)),
                result: nil
            )

        case .workspaceSetAnnotation:
            return try runSetWorkspaceAnnotation(args: args)

        case .workspaceClearAnnotation:
            guard let key = WorkspaceAnnotation.canonicalKey(try requireTextParameter("key", args: args)) else {
                throw AutomationSocketError.invalidPayload(
                    "key must be 1-\(WorkspaceAnnotation.maximumKeyLength) ASCII letters, digits, '.', '_', or '-'"
                )
            }
            let workspaceID = try resolveAnnotationWorkspaceID(key: key, args: args)
            var didClearReleasePullRequest = false
            if key == SidebarSubspacePresentation.annotationKeyPullRequest,
               let coordinator = taskCoordinator,
               let record = coordinator.records.record(taskSpaceWorkspaceID: workspaceID), record.release != nil {
                didClearReleasePullRequest = try coordinator.setReleasePreparationPullRequest(nil, for: record)
            }
            let didClearAnnotation = try requiredStore().send(.clearWorkspaceAnnotation(workspaceID: workspaceID, key: key))
            return .init(
                didMutateState: didClearAnnotation || didClearReleasePullRequest,
                result: nil
            )

        case .workspaceSetDone, .workspaceClearDone:
            let workspaceID = try resolveWorkspaceIDDefaultingToCallerSession(args: args)
            if action == .workspaceSetDone, let workspace = try requiredStore().state.workspacesByID[workspaceID] {
                if workspace.canHoldDoneMark == false {
                    throw AutomationSocketError.invalidPayload(
                        "workspace.set-done applies to task spaces; this workspace is top-level"
                    )
                }
                // Use the same rule as the done checkbox. A mark the task
                // already has stays as it is.
                if workspace.doneAt == nil,
                   let task = sessionRuntimeStore.taskSpaceDoneMarkItem(workspaceID: workspaceID),
                   !task.acceptsDoneMark {
                    if task.hasOpenPullRequest || task.merge != nil {
                        throw AutomationSocketError.invalidPayload(
                            "workspace.set-done does not finish a task with an open pull request or a merge under way; the task finishes when the user merges or archives it"
                        )
                    }
                    throw AutomationSocketError.invalidPayload(
                        "workspace.set-done requires an unfinished task without an open pull request and an agent waiting at the prompt"
                    )
                }
            }
            let doneAt: Date? = action == .workspaceSetDone ? Date() : nil
            return .init(
                didMutateState: try requiredStore().send(.setWorkspaceDone(workspaceID: workspaceID, doneAt: doneAt)),
                result: nil
            )

        case .workspaceSetParent:
            let store = try requiredStore()
            let workspaceID = try resolveWorkspaceID(args: args)
            let parentWorkspaceID: UUID?
            switch try parseParentArgument(args: args, required: true) {
            case .topLevel, .omitted:
                parentWorkspaceID = nil
            case .workspace(let requestedID):
                guard let rootID = store.state.resolvedParentWorkspaceID(forNesting: workspaceID, under: requestedID) else {
                    throw AutomationSocketError.invalidPayload(
                        "parent must be a different workspace in the same window that is not nested under this one"
                    )
                }
                // The link lands on the root, so the caller needs access to
                // both the workspace it named and the one it attaches to.
                try enforceWorkspaceAutomationAccess(requestedID)
                try enforceWorkspaceAutomationAccess(rootID)
                parentWorkspaceID = rootID
            }
            // Reparenting keeps the original spawner; a caller only becomes
            // the spawner of a workspace that had none.
            let spawningSessionID = store.state.workspacesByID[workspaceID]?.spawningSessionID
                ?? callerManagedSession()?.sessionID
            let didMutateState = store.send(
                .setWorkspaceParent(
                    workspaceID: workspaceID,
                    parentWorkspaceID: parentWorkspaceID,
                    spawningSessionID: spawningSessionID
                )
            )
            return .init(
                didMutateState: didMutateState,
                result: [
                    "workspaceID": .string(workspaceID.uuidString),
                    "parentWorkspaceID": store.state.workspacesByID[workspaceID]?.parentWorkspaceID
                        .map { .string($0.uuidString) } ?? .null,
                ]
            )

        case .workspaceClose:
            let workspaceID = try resolveWorkspaceID(args: args)
            let store = try requiredStore()
            // Checked here, in the same main-actor step as the close, so a
            // turn that starts after a caller's last read still stops it.
            if args.boolValue("requireDone") == true, store.state.workspacesByID[workspaceID]?.doneAt == nil {
                throw AutomationSocketError.invalidPayload("the workspace is no longer marked done")
            }
            if let url = args.stringValue("requirePullRequest") {
                guard let workspace = store.state.workspacesByID[workspaceID],
                      let expected = WorkspacePullRequestLink(annotationURL: url),
                      let current = TaskBoard.pullRequestLink(workspace),
                      current.url.lowercased() == expected.url.lowercased() else {
                    throw AutomationSocketError.invalidPayload("the workspace's pull request link changed")
                }
                let documents = webPanelRuntimeRegistry.localDocumentCloseConfirmationSummary(
                    panelIDs: workspace.allPanelsByID.keys
                )
                if documents.dirtyDraftCount + documents.saveInProgressCount > 0 {
                    throw AutomationSocketError.invalidPayload("the workspace has unsaved document changes")
                }
            }
            return .init(
                didMutateState: store.send(
                    .closeWorkspace(workspaceID: workspaceID),
                    source: .appControl(actionID: action.rawValue)
                ),
                result: nil
            )

        case .workspaceTabCreate:
            return try createTerminalTab(args: args)

        case .workspaceTabSelect:
            let workspaceID = try resolveWorkspaceID(args: args)
            let tabID = try resolveWorkspaceTabID(args: args, workspaceID: workspaceID, allowSelectedTabFallback: false)
            return .init(
                didMutateState: try requiredStore().sendNavigation(.selectWorkspaceTab(workspaceID: workspaceID, tabID: tabID)),
                result: nil
            )

        case .workspaceTabMove:
            let workspaceID = try resolveWorkspaceID(args: args)
            let store = try requiredStore()
            guard let workspace = store.state.workspacesByID[workspaceID] else {
                throw AutomationSocketError.invalidPayload("workspaceID does not exist")
            }
            return .init(
                didMutateState: store.send(
                    .moveWorkspaceTab(
                        workspaceID: workspaceID,
                        fromIndex: try resolveRequiredIndex(
                            name: "index",
                            args: args,
                            upperBound: workspace.tabIDs.count,
                            missingMessage: "index is required"
                        ) - 1,
                        toIndex: try resolveRequiredIndex(
                            name: "toIndex",
                            args: args,
                            upperBound: workspace.tabIDs.count,
                            missingMessage: "toIndex is required"
                        ) - 1
                    )
                ),
                result: nil
            )

        case .workspaceTabSelectPrevious:
            let windowID = try resolveWindowID(args: args)
            try enforceSelectedWorkspaceAutomationAccess(windowID: windowID)
            return .init(
                didMutateState: try requiredStore().selectAdjacentWorkspaceTab(
                    preferredWindowID: windowID,
                    direction: .previous
                ),
                result: nil
            )

        case .workspaceTabSelectNext:
            let windowID = try resolveWindowID(args: args)
            try enforceSelectedWorkspaceAutomationAccess(windowID: windowID)
            return .init(
                didMutateState: try requiredStore().selectAdjacentWorkspaceTab(
                    preferredWindowID: windowID,
                    direction: .next
                ),
                result: nil
            )

        case .workspaceTabRename:
            let workspaceID = try resolveWorkspaceID(args: args)
            let tabID = try resolveWorkspaceTabID(args: args, workspaceID: workspaceID, allowSelectedTabFallback: true)
            return .init(
                didMutateState: try requiredStore().send(
                    .setWorkspaceTabCustomTitle(
                        workspaceID: workspaceID,
                        tabID: tabID,
                        title: normalizedOptionalText(args.stringValue("title"))
                    )
                ),
                result: nil
            )

        case .workspaceTabClose:
            let workspaceID = try resolveWorkspaceID(args: args)
            let tabID = try resolveWorkspaceTabID(args: args, workspaceID: workspaceID, allowSelectedTabFallback: true)
            return .init(
                didMutateState: try requiredStore().send(
                    .closeWorkspaceTab(workspaceID: workspaceID, tabID: tabID),
                    source: .appControl(actionID: action.rawValue)
                ),
                result: nil
            )

        case .workspaceReopenLastClosedPanel:
            return .init(
                didMutateState: try requiredStore().sendNavigation(.reopenLastClosedPanel(workspaceID: try resolveWorkspaceID(args: args))),
                result: nil
            )

        case .panelFocusNextUnreadOrActive:
            let windowID = try resolveWindowID(args: args)
            if let target = try requiredStore().nextUnreadOrActivePanelTargetFromCommand(
                preferredWindowID: windowID,
                sessionRuntimeStore: sessionRuntimeStore
            ) {
                try enforceWorkspaceAutomationAccess(target.workspaceID)
            }
            return .init(
                didMutateState: try requiredStore().focusNextUnreadOrActivePanelFromCommand(
                    preferredWindowID: windowID,
                    sessionRuntimeStore: sessionRuntimeStore
                ),
                result: nil
            )

        case .workspaceSplitHorizontal:
            return try split(.horizontal, args: args)

        case .workspaceSplitVertical:
            return try split(.vertical, args: args)

        case .workspaceSplitRight:
            return try splitInDirection(.right, args: args)
        case .workspaceSplitDown:
            return try splitInDirection(.down, args: args)
        case .workspaceSplitLeft:
            return try splitInDirection(.left, args: args)
        case .workspaceSplitUp:
            return try splitInDirection(.up, args: args)

        case .workspaceSplitRightWithProfile:
            return try splitWithProfile(direction: .right, args: args)
        case .workspaceSplitDownWithProfile:
            return try splitWithProfile(direction: .down, args: args)

        case .panelClose:
            let closeResult = focusedPanelCommandController.closeFocusedPanel(
                in: try resolveWorkspaceID(args: args),
                source: .appControl(actionID: action.rawValue),
                confirmationPolicy: .nonInteractive(
                    terminateRunningProcess: try optionalBooleanParameter(
                        "terminateRunningProcess",
                        args: args,
                        defaultValue: false
                    )
                )
            )
            switch closeResult {
            case .closed:
                return .init(didMutateState: true, result: nil)
            case .notHandled:
                return .init(didMutateState: false, result: nil)
            case .confirmationRequired(let reason):
                throw panelCloseError(reason)
            case .blocked(let reason):
                throw panelCloseError(reason)
            case .canceled:
                throw AutomationSocketError.internalError(
                    "panel.close unexpectedly entered an interactive confirmation path"
                )
            }

        case .workspaceFocusSlotPrevious:
            return try focusSlot(.previous, args: args)
        case .workspaceFocusSlotNext:
            return try focusSlot(.next, args: args)
        case .workspaceFocusSlotLeft:
            return try focusSlot(.left, args: args)
        case .workspaceFocusSlotRight:
            return try focusSlot(.right, args: args)
        case .workspaceFocusSlotUp:
            return try focusSlot(.up, args: args)
        case .workspaceFocusSlotDown:
            return try focusSlot(.down, args: args)

        case .workspaceFocusPanel:
            guard let panelID = args.uuid("panelID") else {
                throw AutomationSocketError.invalidPayload("panelID must be a UUID")
            }
            let workspaceID = try resolveWorkspaceID(args: args)
            let store = try requiredStore()
            guard store.state.workspacesByID[workspaceID]?.panelState(for: panelID) != nil else {
                throw AutomationSocketError.invalidPayload("panelID does not belong to workspaceID")
            }
            return .init(
                didMutateState: store.focusPanel(containing: panelID),
                result: nil
            )

        case .workspaceResizeSplitLeft:
            return try resizeSplit(.left, args: args)
        case .workspaceResizeSplitRight:
            return try resizeSplit(.right, args: args)
        case .workspaceResizeSplitUp:
            return try resizeSplit(.up, args: args)
        case .workspaceResizeSplitDown:
            return try resizeSplit(.down, args: args)

        case .workspaceEqualizeSplits:
            return .init(
                didMutateState: try requiredStore().send(.equalizeLayoutSplits(workspaceID: try resolveWorkspaceID(args: args))),
                result: nil
            )

        case .panelCreateBrowser:
            return .init(
                didMutateState: try requiredStore().createBrowserPanel(
                    workspaceID: try resolveWorkspaceID(args: args),
                    request: BrowserPanelCreateRequest(
                        initialURL: normalizedOptionalText(args.stringValue("url")),
                        placementOverride: try webPanelPlacement(args: args)
                    )
                ),
                result: nil
            )

        case .panelCreateLocalDocument:
            guard let filePath = normalizedOptionalText(args.stringValue("filePath")) else {
                throw AutomationSocketError.invalidPayload("filePath is required")
            }
            return .init(
                didMutateState: try requiredStore().createLocalDocumentPanel(
                    workspaceID: try resolveWorkspaceID(args: args),
                    request: LocalDocumentPanelCreateRequest(
                        filePath: filePath,
                        placementOverride: try webPanelPlacement(args: args)
                    )
                ),
                result: nil
            )

        case .panelScratchpadSetContent:
            return try setScratchpadContent(args: args)
        case .panelScratchpadPatchContent:
            return try patchScratchpadContent(args: args)
        case .panelScratchpadRebind:
            return try rebindScratchpad(args: args)
        case .panelScratchpadExport:
            return try exportScratchpad(args: args)
        case .panelScratchpadUpdateMetadata, .panelScratchpadMakeDefault, .panelScratchpadUnbind:
            return try manageScratchpad(action: action, args: args)
        #if os(Linux)
        case .workspaceScratchpadKeep, .workspaceScratchpadOpen, .workspaceScratchpadExport,
             .workspaceScratchpadDelete, .workspaceSynopsisSet, .workspaceTaskContextSet:
            return try runWorkspaceOverviewAction(action, args: args)
        #endif

        case .panelLocalDocumentSearchStart:
            let resolved = try resolveLocalDocumentTarget(payload: args)
            let runtime = webPanelRuntimeRegistry.localDocumentRuntime(for: resolved.panelID, forAutomation: true)
            runtime.apply(webState: resolved.webState)
            return .init(
                didMutateState: runtime.startSearch(),
                result: nil
            )

        case .panelLocalDocumentSearchUpdateQuery:
            guard let query = args.stringValue("query") else {
                throw AutomationSocketError.invalidPayload("query is required")
            }
            let resolved = try resolveLocalDocumentTarget(payload: args)
            let runtime = webPanelRuntimeRegistry.localDocumentRuntime(for: resolved.panelID, forAutomation: true)
            runtime.apply(webState: resolved.webState)
            let before = runtime.searchState()
            runtime.updateSearchQuery(query)
            return .init(
                didMutateState: before != runtime.searchState(),
                result: nil
            )

        case .panelLocalDocumentSearchNext:
            let resolved = try resolveLocalDocumentTarget(payload: args)
            let runtime = webPanelRuntimeRegistry.localDocumentRuntime(for: resolved.panelID, forAutomation: true)
            runtime.apply(webState: resolved.webState)
            return .init(
                didMutateState: runtime.findNext(),
                result: nil
            )

        case .panelLocalDocumentSearchPrevious:
            let resolved = try resolveLocalDocumentTarget(payload: args)
            let runtime = webPanelRuntimeRegistry.localDocumentRuntime(for: resolved.panelID, forAutomation: true)
            runtime.apply(webState: resolved.webState)
            return .init(
                didMutateState: runtime.findPrevious(),
                result: nil
            )

        case .panelLocalDocumentSearchHide:
            let resolved = try resolveLocalDocumentTarget(payload: args)
            let runtime = webPanelRuntimeRegistry.localDocumentRuntime(for: resolved.panelID, forAutomation: true)
            runtime.apply(webState: resolved.webState)
            return .init(
                didMutateState: runtime.endSearch(),
                result: nil
            )

        case .panelFocusModeToggle:
            return .init(
                didMutateState: terminalRuntimeRegistry.toggleFocusedPanelMode(workspaceID: try resolveWorkspaceID(args: args)),
                result: nil
            )

        case .appFontIncrease:
            return .init(didMutateState: try requiredStore().send(.increaseWindowTerminalFont(windowID: try resolveWindowID(args: args))), result: nil)
        case .appFontDecrease:
            return .init(didMutateState: try requiredStore().send(.decreaseWindowTerminalFont(windowID: try resolveWindowID(args: args))), result: nil)
        case .appFontReset:
            return .init(didMutateState: try requiredStore().send(.resetWindowTerminalFont(windowID: try resolveWindowID(args: args))), result: nil)
        case .appMarkdownTextIncrease:
            return .init(didMutateState: try requiredStore().send(.increaseWindowMarkdownTextScale(windowID: try resolveWindowID(args: args))), result: nil)
        case .appMarkdownTextDecrease:
            return .init(didMutateState: try requiredStore().send(.decreaseWindowMarkdownTextScale(windowID: try resolveWindowID(args: args))), result: nil)
        case .appMarkdownTextReset:
            return .init(didMutateState: try requiredStore().send(.resetWindowMarkdownTextScale(windowID: try resolveWindowID(args: args))), result: nil)

        case .panelBrowserReload:
            guard args.stringValue("panelID") != nil else {
                throw AutomationSocketError.invalidPayload("panelID is required")
            }
            let target = try resolveBrowserTarget(payload: args)
            guard target.webState.restorableURL != nil else {
                throw AutomationSocketError.invalidPayload("browser panel has no URL to reload")
            }
            let runtime = webPanelRuntimeRegistry.browserRuntime(for: target.panelID, forAutomation: true)
            runtime.reload(webState: target.webState)
            return .init(didMutateState: false, result: [
                "workspaceID": .string(target.workspaceID.uuidString),
                "panelID": .string(target.panelID.uuidString),
            ])

        case .appBrowserZoomIncrease:
            return try browserZoomAction(action: .increase, args: args)
        case .appBrowserZoomDecrease:
            return try browserZoomAction(action: .decrease, args: args)
        case .appBrowserZoomReset:
            return try browserZoomAction(action: .reset, args: args)

        case .agentLaunch:
            guard let profileID = normalizedOptionalText(args.stringValue("profileID")) else {
                throw AutomationSocketError.invalidPayload("profileID is required")
            }
            let target = try resolveTerminalActionTarget(args: args, forLaunch: true)
            let result = try agentLaunchService.launch(
                profileID: profileID,
                workspaceID: target.workspaceID,
                panelID: target.panelID,
                cwd: normalizedOptionalText(args.stringValue("cwd")),
                environment: try agentLaunchEnvironment(args: args),
                model: args.stringValue("model"),
                reasoningEffort: args.stringValue("reasoningEffort"),
                initialPrompt: args.stringValue("initialPrompt"),
                initialCommands: try agentLaunchInitialCommands(args: args),
                forkFromSessionID: try agentLaunchForkSource(args: args),
                additionalDirectories: try agentLaunchStringArray("additionalDirectories", args: args),
                inheritedScopedWorkspaceIDs: inheritedWorkspaceScopeForChildLaunch(),
                parentSessionID: parentSessionIDForChildLaunch(),
                focusPolicy: .preserveFirstResponder
            )
            try bindWorkspaceToScopedCallerIfNeeded(result.workspaceID, operation: action.rawValue)
            var response: [String: AutomationJSONValue] = [
                "profileID": .string(result.agent.rawValue),
                "agent": .string(result.agent.rawValue),
                "displayName": .string(result.displayName),
                "sessionID": .string(result.sessionID),
                "windowID": .string(result.windowID.uuidString),
                "workspaceID": .string(result.workspaceID.uuidString),
                "tabID": .string(target.tabID.uuidString),
                "panelID": .string(result.panelID.uuidString),
                "command": .string(result.commandLine),
            ]
            if let cwd = result.cwd {
                response["cwd"] = .string(cwd)
            }
            if let repoRoot = result.repoRoot {
                response["repoRoot"] = .string(repoRoot)
            }
            return .init(didMutateState: true, result: response)

        case .configReload:
            guard let reloadConfigurationAction else {
                throw AutomationSocketError.invalidPayload("config.reload is unavailable in this launch context")
            }
            reloadConfigurationAction()
            return .init(didMutateState: true, result: nil)

        case .terminalSendText:
            guard let text = args.stringValue("text") else {
                throw AutomationSocketError.invalidPayload("text is required")
            }
            let submit = args.boolValue("submit") ?? false
            let allowUnavailable = args.boolValue("allowUnavailable") ?? false
            let resolved = try resolveTerminalTarget(payload: args)
            try enforceExpectedSessionIfPresent(args["expectedSessionID"], panelID: resolved.panelID)
            if terminalRuntimeRegistry.sendText(
                text,
                submit: submit,
                panelID: resolved.panelID,
                focusPolicy: .preserveFirstResponder
            ) {
                recordPendingParentSessionIDForSendTextIfNeeded(targetPanelID: resolved.panelID)
                return .init(
                    didMutateState: false,
                    result: [
                        "workspaceID": .string(resolved.workspaceID.uuidString),
                        "panelID": .string(resolved.panelID.uuidString),
                        "submitted": .bool(submit),
                        "available": .bool(true),
                    ]
                )
            }
            if allowUnavailable {
                return .init(
                    didMutateState: false,
                    result: [
                        "workspaceID": .string(resolved.workspaceID.uuidString),
                        "panelID": .string(resolved.panelID.uuidString),
                        "submitted": .bool(submit),
                        "available": .bool(false),
                    ]
                )
            }
            throw AutomationSocketError.invalidPayload("terminal surface unavailable for panelID \(resolved.panelID.uuidString)")

        case .sessionExitAfterTurn:
            let resolved = try resolveTerminalTarget(payload: args)
            guard let rawSessionID = args["expectedSessionID"] else {
                throw AutomationSocketError.invalidPayload("expectedSessionID is required")
            }
            try enforceExpectedSessionIfPresent(rawSessionID, panelID: resolved.panelID)
            guard let sessionExitController = sessionRuntimeStore.sessionExitController else {
                throw AutomationSocketError.invalidPayload("session.exit-after-turn is unavailable in this launch context")
            }
            let armed: SessionExitController.ArmedExit
            do {
                armed = try sessionExitController.armExitAfterTurn(
                    panelID: resolved.panelID,
                    expectedSessionID: args.stringValue("expectedSessionID") ?? ""
                )
            } catch SessionExitController.ArmError.sessionNotInPanel {
                throw AutomationSocketError.invalidPayload("panel does not host the expected managed session")
            } catch SessionExitController.ArmError.unsupportedAgent(let agent) {
                throw AutomationSocketError.invalidPayload("\(agent.displayName) has no verified native exit command")
            } catch SessionExitController.ArmError.sessionInTaskSpace {
                throw AutomationSocketError.invalidPayload("the session runs in a task space, which is marked done instead of exiting")
            } catch {
                throw AutomationSocketError.invalidPayload("the session is not in a running turn")
            }
            return .init(
                didMutateState: false,
                result: [
                    "workspaceID": .string(resolved.workspaceID.uuidString),
                    "panelID": .string(resolved.panelID.uuidString),
                    "sessionID": .string(armed.sessionID),
                    "exitCommand": .string(armed.exitCommand),
                    "armed": .bool(true),
                ]
            )

        case .terminalDropImageFiles:
            let rawFiles = args.stringArrayValue("files")
            guard rawFiles.isEmpty == false else {
                throw AutomationSocketError.invalidPayload("files must include at least one path")
            }
            let normalizedFiles: [String]
            do {
                normalizedFiles = try SocketEventNormalizer.normalizeFiles(rawFiles, cwd: args.stringValue("cwd"))
            } catch let normalizationError as SocketEventNormalizationError {
                switch normalizationError {
                case .missingCWDForRelativePath(let path):
                    throw AutomationSocketError.invalidPayload("cwd is required when files include relative path: \(path)")
                }
            }
            let allowUnavailable = args.boolValue("allowUnavailable") ?? false
            let resolved = try resolveTerminalTarget(payload: args)
            switch terminalRuntimeRegistry.automationDropFiles(normalizedFiles, panelID: resolved.panelID) {
            case .sent(let fileCount):
                return .init(
                    didMutateState: false,
                    result: [
                        "workspaceID": .string(resolved.workspaceID.uuidString),
                        "panelID": .string(resolved.panelID.uuidString),
                        "requestedFileCount": .int(normalizedFiles.count),
                        "acceptedFileCount": .int(fileCount),
                        "acceptedImageCount": .int(fileCount),
                        "available": .bool(true),
                    ]
                )
            case .noFiles:
                throw AutomationSocketError.invalidPayload("files payload did not contain any local file paths")
            case .unavailableSurface:
                if allowUnavailable {
                    return .init(
                        didMutateState: false,
                        result: [
                            "workspaceID": .string(resolved.workspaceID.uuidString),
                            "panelID": .string(resolved.panelID.uuidString),
                            "requestedFileCount": .int(normalizedFiles.count),
                            "acceptedFileCount": .int(0),
                            "acceptedImageCount": .int(0),
                            "available": .bool(false),
                        ]
                    )
                }
                throw AutomationSocketError.invalidPayload("terminal surface unavailable for panelID \(resolved.panelID.uuidString)")
            }

        case .taskCreate, .taskRetry, .taskRestartAgent, .taskRecoverFable, .taskDelete, .taskSetWorkspace, .taskSetRelease, .taskStartWork, .taskSend, .taskWatch,
             .taskUnwatch, .taskMerge, .taskRequestMerge, .taskCancelMerge, .taskCleanUp, .taskReadyForReview, .taskNeedsReply,
             .taskAnswer, .taskWaiting, .taskProductionDown, .taskMarkDone, .taskArchive, .taskReleaseComplete:
            return try runTaskAction(action, args: args)

        case .webhookAdd, .webhookSet, .webhookRemove, .webhookTest:
            return try runWebhookAction(action, args: args)

        case .coordinatorOpen, .coordinatorRestart:
            throw AutomationSocketError.invalidPayload("\(action.rawValue) waits for the agent to start; send it through app_control.run_action")

        case .coordinatorSend:
            return try runCoordinatorSend(args: args)

        case .coordinatorReply:
            return try runCoordinatorReply(args: args)

        case .coordinatorAnswerQuestion:
            return try runCoordinatorAnswerQuestion(args: args)

        case .coordinatorWake:
            return try runCoordinatorWake(args: args)

        case .coordinatorWatch:
            return try runCoordinatorWatch(args: args)

        case .taskRelease:
            return try runTaskRelease(workspaceID: try resolveWorkspaceIDDefaultingToCallerSession(args: args), args: args)

        case .taskAdopt:
            return try runTaskAdopt(workspaceID: try resolveWorkspaceIDDefaultingToCallerSession(args: args))

        case .windowTasksShow, .windowTasksHide:
            guard taskCoordinator != nil else {
                throw AutomationSocketError.invalidPayload("\(action.rawValue) needs the task system")
            }
            return .init(
                didMutateState: try requiredStore().send(.setTasksViewShown(
                    windowID: try resolveWindowID(args: args),
                    shown: action == .windowTasksShow
                )),
                result: nil
            )

        case .windowSidebarSetSegment:
            guard taskCoordinator != nil else {
                throw AutomationSocketError.invalidPayload("\(action.rawValue) needs the task system")
            }
            guard let rawSegment = args.stringValue("segment"), let segment = SidebarSegment(name: rawSegment) else {
                throw AutomationSocketError.invalidPayload("segment must be all or needsYou")
            }
            return .init(
                didMutateState: try requiredStore().send(.setSidebarSegment(windowID: try resolveWindowID(args: args), segment: segment)),
                result: nil
            )
        }
        }
    }

    func runActionAsync(
        id rawID: String,
        args: [String: AutomationJSONValue],
        context: AutomationRequestContext = AutomationRequestContext(
            callerSessionID: nil,
            commandName: "app_control.run_action"
        )
    ) async throws -> AppControlActionOutcome {
        if AppControlActionID.resolve(rawID) == .taskCreate {
            let (coordinator, request, caller) = try withRequestContext(context) {
                try validateTabParameter(args, descriptor: AppControlActionID.taskCreate.descriptor)
                return try taskCreateInputs(args: args)
            }
            let (ready, made) = try await makeTaskNewProject(coordinator, request, caller: caller)
            let preparation: TaskCreatePreparation
            do {
                preparation = try withRequestContext(context) {
                    try prepareTaskCreate(coordinator, ready, caller: caller)
                }
            } catch {
                coordinator.removeNewProject(made)
                throw error
            }
            return try await finishTaskCreate(coordinator, preparation)
        }
        if AppControlActionID.resolve(rawID) == .webhookTest {
            let (service, name) = try withRequestContext(context) { try prepareWebhookTest(args: args) }
            return try await runWebhookTest(service: service, name: name)
        }
        if AppControlActionID.resolve(rawID) == .taskRestartAgent {
            let (coordinator, taskID, conversationID) = try withRequestContext(context) {
                try validateTabParameter(args, descriptor: AppControlActionID.taskRestartAgent.descriptor)
                return try prepareTaskRestartAgent(args: args)
            }
            return try await finishTaskRestartAgent(coordinator, taskID: taskID, conversationID: conversationID)
        }
        if AppControlActionID.resolve(rawID) == .taskSend {
            let preparation = try withRequestContext(context) {
                try validateTabParameter(args, descriptor: AppControlActionID.taskSend.descriptor)
                return try prepareTaskSend(args: args)
            }
            if let (coordinator, taskID, text, from, fromChild) = preparation {
                return try await finishTaskSend(coordinator, taskID: taskID, text: text, from: from, fromChild: fromChild)
            }
        }
        if AppControlActionID.resolve(rawID) == .taskArchive {
            let (coordinator, taskID, options, dryRun) = try withRequestContext(context) {
                try prepareTaskArchive(args: args)
            }
            return try await finishTaskArchive(coordinator, taskID: taskID, options: options, dryRun: dryRun)
        }
        if AppControlActionID.resolve(rawID) == .taskReleaseComplete {
            let (coordinator, caller, tags) = try withRequestContext(context) {
                try validateTabParameter(args, descriptor: AppControlActionID.taskReleaseComplete.descriptor)
                return try prepareTaskReleaseCompletion(args: args)
            }
            return try await finishTaskReleaseCompletion(coordinator, caller: caller, tags: tags)
        }
        if AppControlActionID.resolve(rawID) == .taskMerge {
            let preparation = try withRequestContext(context) {
                try validateTabParameter(args, descriptor: AppControlActionID.taskMerge.descriptor)
                return try prepareTaskMerge(args: args)
            }
            return try await finishTaskMerge(preparation)
        }
        if let action = AppControlActionID.resolve(rawID), action == .coordinatorOpen || action == .coordinatorRestart {
            let preparation = try withRequestContext(context) {
                try validateTabParameter(args, descriptor: action.descriptor)
                return try prepareCoordinatorStart(action, args: args)
            }
            return try await finishCoordinatorStart(action, preparation: preparation)
        }
        guard AppControlActionID.resolve(rawID) == .agentLaunch else {
            return try runAction(id: rawID, args: args, context: context)
        }

        let preparation = try withRequestContext(context) {
            guard let profileID = normalizedOptionalText(args.stringValue("profileID")) else {
                throw AutomationSocketError.invalidPayload("profileID is required")
            }
            let target = try resolveTerminalActionTarget(args: args, forLaunch: true)
            return AsyncAgentLaunchPreparation(
                profileID: profileID,
                workspaceID: target.workspaceID,
                tabID: target.tabID,
                panelID: target.panelID,
                cwd: normalizedOptionalText(args.stringValue("cwd")),
                environment: try agentLaunchEnvironment(args: args),
                model: args.stringValue("model"),
                reasoningEffort: args.stringValue("reasoningEffort"),
                initialPrompt: args.stringValue("initialPrompt"),
                initialCommands: try agentLaunchInitialCommands(args: args),
                forkFromSessionID: try agentLaunchForkSource(args: args),
                additionalDirectories: try agentLaunchStringArray("additionalDirectories", args: args),
                inheritedScopedWorkspaceIDs: inheritedWorkspaceScopeForChildLaunch(),
                parentSessionID: parentSessionIDForChildLaunch()
            )
        }

        let result = try await agentLaunchService.launchAsync(
            profileID: preparation.profileID,
            workspaceID: preparation.workspaceID,
            panelID: preparation.panelID,
            cwd: preparation.cwd,
            environment: preparation.environment,
            model: preparation.model,
            reasoningEffort: preparation.reasoningEffort,
            initialPrompt: preparation.initialPrompt,
            initialCommands: preparation.initialCommands,
            forkFromSessionID: preparation.forkFromSessionID,
            additionalDirectories: preparation.additionalDirectories,
            inheritedScopedWorkspaceIDs: preparation.inheritedScopedWorkspaceIDs,
            parentSessionID: preparation.parentSessionID,
            focusPolicy: .preserveFirstResponder
        )
        try withRequestContext(context) {
            try bindWorkspaceToScopedCallerIfNeeded(result.workspaceID, operation: rawID)
        }

        var response: [String: AutomationJSONValue] = [
            "profileID": .string(result.agent.rawValue),
            "agent": .string(result.agent.rawValue),
            "displayName": .string(result.displayName),
            "sessionID": .string(result.sessionID),
            "windowID": .string(result.windowID.uuidString),
            "workspaceID": .string(result.workspaceID.uuidString),
            "tabID": .string(preparation.tabID.uuidString),
            "panelID": .string(result.panelID.uuidString),
            "command": .string(result.commandLine),
        ]
        if let cwd = result.cwd { response["cwd"] = .string(cwd) }
        if let repoRoot = result.repoRoot { response["repoRoot"] = .string(repoRoot) }
        return .init(didMutateState: true, result: response)
    }

    func runQuery(
        id rawID: String,
        args: [String: AutomationJSONValue],
        context: AutomationRequestContext = AutomationRequestContext(callerSessionID: nil, commandName: "app_control.run_query")
    ) throws -> [String: AutomationJSONValue] {
        try withRequestContext(context) {
        guard let query = AppControlQueryID.resolve(rawID) else {
            throw AutomationSocketError.invalidPayload("unsupported query: \(rawID)")
        }
        try validateTabParameter(args, descriptor: query.descriptor)

        switch query {
        case .annotationKeys:
            // This selector-free catalog is intentionally runtime-global even
            // for workspace-scoped callers. It exposes key strings only; the
            // workspace access boundary still protects annotation contents.
            return try annotationKeysSnapshot()

        case .workspaceList:
            return try workspaceListSnapshot(windowID: try optionalUUIDParameter("windowID", args: args))

        case .workspaceSnapshot:
            return try workspaceSnapshot(workspaceID: try resolveWorkspaceID(args: args))

        case .terminalState:
            let resolved = try resolveTerminalTarget(payload: args)
            return try terminalStateSnapshot(
                windowID: resolved.windowID,
                workspaceID: resolved.workspaceID,
                panelID: resolved.panelID
            )

        case .terminalVisibleText:
            return try terminalVisibleTextResult(args: args)

        case .panelLocalDocumentState:
            let resolved = try resolveLocalDocumentTarget(payload: args)
            let runtime = webPanelRuntimeRegistry.localDocumentRuntime(for: resolved.panelID, forAutomation: true)
            runtime.apply(webState: resolved.webState)
            return localDocumentPanelStateSnapshot(
                workspaceID: resolved.workspaceID,
                panelID: resolved.panelID,
                webState: resolved.webState,
                runtimeState: runtime.automationState()
            )

        case .panelBrowserState:
            let resolved = try resolveBrowserTarget(payload: args)
            let runtime = webPanelRuntimeRegistry.browserRuntime(for: resolved.panelID, forAutomation: true)
            runtime.apply(webState: resolved.webState)
            return browserPanelStateSnapshot(
                workspaceID: resolved.workspaceID,
                panelID: resolved.panelID,
                webState: resolved.webState,
                runtimeState: runtime.automationState()
            )

        case .panelScratchpadLookup, .panelScratchpadList:
            let sessionID = try scratchpadSessionID(args: args)
            guard let record = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID) else {
                throw AutomationSocketError.invalidPayload("sessionID does not refer to an active session")
            }
            let store = try requiredStore()
            if query == .panelScratchpadList {
                let panels = store.linkedScratchpadPanels(sessionID: sessionID)
                let entries = try panels.map { target in
                    try enforceWorkspaceAutomationAccess(target.workspaceID)
                    return AutomationJSONValue.object(try scratchpadLookupSnapshot(sessionID: sessionID, target: target))
                }
                return [
                    "sessionID": .string(sessionID),
                    "defaultDocumentID": store.defaultScratchpadPanel(sessionID: sessionID)
                        .map { .string($0.documentID.uuidString) } ?? .null,
                    "scratchpads": .array(entries),
                ]
            }
            guard let target = try sessionScratchpadTarget(
                sessionID: sessionID, documentID: try scratchpadDocumentID(args: args)
            ) else {
                return scratchpadLookupSnapshot(sessionRecord: record)
            }
            return try scratchpadLookupSnapshot(sessionID: sessionID, target: target)

        case .panelScratchpadState:
            let resolved = try resolveScratchpadTarget(payload: args)
            let runtime = webPanelRuntimeRegistry.scratchpadRuntime(for: resolved.panelID, forAutomation: true)
            runtime.apply(webState: resolved.webState)
            return scratchpadPanelStateSnapshot(
                workspaceID: resolved.workspaceID,
                panelID: resolved.panelID,
                webState: resolved.webState,
                runtimeState: runtime.automationState()
            )

        case .agentProfileState:
            guard let profileID = normalizedOptionalText(args.stringValue("profileID")) else {
                throw AutomationSocketError.invalidPayload("profileID is required")
            }
            // Profile-scoped and read-only: it inspects configuration and the
            // filesystem, never a workspace, so no workspace access check applies.
            return agentProfileStateSnapshot(
                try agentLaunchService.profileExecutableState(profileID: profileID)
            )

        case .taskGet, .taskList, .taskWorkspaceChoices, .taskWatches:
            return try runTaskQuery(query, args: args)

        case .coordinatorGet:
            return try coordinatorQuery()

        case .coordinatorReplies:
            return try coordinatorRepliesQuery(args: args)

        case .webhookList:
            return try runWebhookList(args: args)

        #if os(Linux)
        case .workspaceOverview, .workspaceScratchpadList, .workspaceTaskContext:
            return try runWorkspaceOverviewQuery(query, args: args)
        #endif
        }
        }
    }

    private func agentProfileStateSnapshot(
        _ state: AgentProfileExecutableState
    ) -> [String: AutomationJSONValue] {
        var snapshot: [String: AutomationJSONValue] = [
            "profileID": .string(state.profileID),
            "displayName": .string(state.displayName),
            "command": .string(state.command),
            "argumentCount": .int(state.argumentCount),
            "source": .string(state.source.rawValue),
            "commandIsExplicitPath": .bool(state.commandIsExplicitPath),
            "executablePath": state.executablePath.map { AutomationJSONValue.string($0) } ?? .null,
            "resolved": .bool(state.executablePath != nil),
            "fallbackProbeUsed": .bool(state.fallbackProbeUsed),
            "directExecutableProbeUsed": .bool(state.directExecutableProbeUsed),
        ]
        snapshot["failure"] = state.failure.map { AutomationJSONValue.string($0.rawValue) } ?? .null
        return snapshot
    }
}

// Shared by the terminal-target resolver in AppControlTerminalTarget.swift.
extension AppControlExecutor {
    func requiredStore() throws -> AppStore {
        guard let store else {
            throw AutomationSocketError.internalError("app store unavailable")
        }
        return store
    }

    func requestContext() -> AutomationRequestContext {
        currentRequestContext ?? AutomationRequestContext(
            callerSessionID: nil,
            commandName: "app_control"
        )
    }

    func enforceWorkspaceAutomationAccess(_ workspaceID: UUID) throws {
        let context = requestContext()
        guard sessionRuntimeStore.allowsWorkspaceAutomation(
            callerSessionID: context.callerSessionID,
            of: workspaceID
        ) else {
            ToasttyLog.warning(
                "Denied workspace-scoped app-control request",
                category: .automation,
                metadata: [
                    "caller_session_id": context.callerSessionID ?? "none",
                    "command": context.commandName,
                    "workspace_id": workspaceID.uuidString,
                ]
            )
            throw AutomationSocketError.scopeDenied(workspaceID: workspaceID)
        }
    }

    func callerIsWorkspaceScoped(sessionID: String) -> Bool {
        sessionRuntimeStore.isWorkspaceScoped(sessionID: sessionID)
    }

    func callerMayAutomateWorkspace(_ workspaceID: UUID) -> Bool {
        sessionRuntimeStore.allowsWorkspaceAutomation(
            callerSessionID: requestContext().callerSessionID,
            of: workspaceID
        )
    }

    func callerManagedSession() -> SessionRecord? {
        guard let callerSessionID = requestContext().callerSessionID,
              let session = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: callerSessionID),
              session.agent != .processWatch else {
            return nil
        }
        return session
    }

    func optionalBooleanParameter(
        _ name: String,
        args: [String: AutomationJSONValue],
        defaultValue: Bool
    ) throws -> Bool {
        guard args[name] != nil else { return defaultValue }
        guard let value = args.boolValue(name) else {
            throw AutomationSocketError.invalidPayload("\(name) must be a boolean")
        }
        return value
    }

    func resolveWorkspaceSelection(args: [String: AutomationJSONValue]) throws -> WindowWorkspaceSelection {
        let store = try requiredStore()
        if let rawWorkspaceID = args.stringValue("workspaceID") {
            guard let workspaceID = UUID(uuidString: rawWorkspaceID) else {
                throw AutomationSocketError.invalidPayload("workspaceID must be a UUID")
            }
            guard let selection = store.state.workspaceSelection(containingWorkspaceID: workspaceID) else {
                throw AutomationSocketError.invalidPayload("workspaceID does not exist")
            }
            if let rawWindowID = args.stringValue("windowID") {
                guard let windowID = UUID(uuidString: rawWindowID) else {
                    throw AutomationSocketError.invalidPayload("windowID must be a UUID")
                }
                guard selection.windowID == windowID else {
                    throw AutomationSocketError.invalidPayload("workspaceID does not belong to windowID")
                }
            }
            return selection
        }

        if let rawWindowID = args.stringValue("windowID") {
            guard let windowID = UUID(uuidString: rawWindowID) else {
                throw AutomationSocketError.invalidPayload("windowID must be a UUID")
            }
            guard let selection = store.state.workspaceSelection(in: windowID) else {
                throw AutomationSocketError.invalidPayload("windowID does not exist")
            }
            return selection
        }

        if let selection = store.state.soleWorkspaceSelection() {
            return selection
        }

        if store.state.windows.isEmpty {
            throw AutomationSocketError.invalidPayload("no window is available")
        }

        throw AutomationSocketError.invalidPayload("workspaceID or windowID is required when multiple windows exist")
    }

    func optionalUUIDParameter(
        _ key: String,
        args: [String: AutomationJSONValue]
    ) throws -> UUID? {
        guard let value = args[key] else {
            return nil
        }
        guard case .string(let rawValue) = value,
              let uuid = UUID(uuidString: rawValue) else {
            throw AutomationSocketError.invalidPayload("\(key) must be a UUID")
        }
        return uuid
    }
}

private extension AppControlExecutor {
    struct AsyncAgentLaunchPreparation {
        let profileID: String
        let workspaceID: UUID
        let tabID: UUID
        let panelID: UUID
        let cwd: String?
        let environment: [String: String]
        let model: String?
        let reasoningEffort: String?
        let initialPrompt: String?
        let initialCommands: [String]
        let forkFromSessionID: String?
        let additionalDirectories: [String]
        let inheritedScopedWorkspaceIDs: Set<UUID>?
        let parentSessionID: String?
    }

    enum BrowserZoomAction {
        case increase
        case decrease
        case reset
    }

    func withRequestContext<T>(
        _ context: AutomationRequestContext,
        _ body: () throws -> T
    ) rethrows -> T {
        let previousContext = currentRequestContext
        currentRequestContext = context
        defer { currentRequestContext = previousContext }
        return try body()
    }

    func callerMayAutomate(_ workspaceID: UUID) -> Bool {
        sessionRuntimeStore.allowsWorkspaceAutomation(
            callerSessionID: requestContext().callerSessionID,
            of: workspaceID
        )
    }

    func enforceSelectedWorkspaceAutomationAccess(windowID: UUID) throws {
        let store = try requiredStore()
        guard let workspaceID = store.state.selectedWorkspaceID(in: windowID) else {
            throw AutomationSocketError.invalidPayload("windowID does not have a selected workspace")
        }
        try enforceWorkspaceAutomationAccess(workspaceID)
    }

    func enforceWorkspaceAutomationAccessForSession(_ sessionID: String) throws {
        guard let record = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID) else {
            throw AutomationSocketError.invalidPayload("sessionID does not refer to an active session")
        }
        try enforceWorkspaceAutomationAccess(record.workspaceID)
    }

    func enforceExpectedSessionIfPresent(_ value: AutomationJSONValue?, panelID: UUID) throws {
        guard let value else { return }
        guard case .string(let rawSessionID) = value else {
            throw AutomationSocketError.invalidPayload("expectedSessionID must be a string")
        }
        guard let expectedSessionID = normalizedOptionalText(rawSessionID) else {
            throw AutomationSocketError.invalidPayload("expectedSessionID must be a non-empty string")
        }
        guard sessionRuntimeStore.sessionRegistry.activeSession(for: panelID)?.sessionID == expectedSessionID else {
            throw AutomationSocketError.invalidPayload(
                "expectedSessionID does not match the active managed session for panelID \(panelID.uuidString)"
            )
        }
    }

    func inheritedWorkspaceScopeForChildLaunch() -> Set<UUID>? {
        guard let callerSessionID = requestContext().callerSessionID,
              sessionRuntimeStore.isWorkspaceScoped(sessionID: callerSessionID) else {
            return nil
        }
        return sessionRuntimeStore.effectiveWorkspaceScope(sessionID: callerSessionID)
    }

    enum ParentWorkspaceArgument {
        case omitted
        case topLevel
        case workspace(UUID)
    }

    /// Parses the `parent` argument without applying any default policy.
    func parseParentArgument(
        args: [String: AutomationJSONValue],
        required: Bool
    ) throws -> ParentWorkspaceArgument {
        guard let rawValue = normalizedOptionalText(args.stringValue("parent")) else {
            if required {
                throw AutomationSocketError.invalidPayload("parent is required: a workspace ID or none")
            }
            return .omitted
        }
        if rawValue.lowercased() == "none" {
            return .topLevel
        }
        guard let parentWorkspaceID = UUID(uuidString: rawValue) else {
            throw AutomationSocketError.invalidPayload("parent must be a workspace ID or none")
        }
        return .workspace(parentWorkspaceID)
    }

    /// The calling managed agent session, if the request came from one.
    /// Process watches are not agents and never count as spawners.
    func parentSessionIDForChildLaunch() -> String? {
        guard let callerSessionID = requestContext().callerSessionID,
              let caller = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: callerSessionID),
              caller.agent != .processWatch else {
            return nil
        }
        return caller.sessionID
    }

    func recordPendingParentSessionIDForSendTextIfNeeded(targetPanelID: UUID) {
        guard let parentSessionID = parentSessionIDForChildLaunch() else {
            return
        }
        sessionRuntimeStore.recordPendingPanelParentSessionID(
            parentSessionID: parentSessionID,
            forPanelID: targetPanelID
        )
    }

    func bindWorkspaceToScopedCallerIfNeeded(
        _ workspaceID: UUID,
        operation: String
    ) throws {
        guard let callerSessionID = requestContext().callerSessionID,
              sessionRuntimeStore.isWorkspaceScoped(sessionID: callerSessionID),
              sessionRuntimeStore.allowsWorkspaceAutomation(
                  callerSessionID: callerSessionID,
                  of: workspaceID
              ) == false else {
            return
        }
        guard sessionRuntimeStore.addScope(sessionID: callerSessionID, workspaceIDs: [workspaceID]) else {
            if sessionRuntimeStore.allowsWorkspaceAutomation(
                callerSessionID: callerSessionID,
                of: workspaceID
            ) {
                return
            }
            throw AutomationSocketError.internalError("\(operation) created or resolved workspace \(workspaceID.uuidString) but failed to bind it to caller scope")
        }
    }

    func scopedTerminalTarget(
        windowID: UUID,
        workspaceID: UUID,
        panelID: UUID
    ) throws -> (windowID: UUID, workspaceID: UUID, panelID: UUID) {
        try enforceWorkspaceAutomationAccess(workspaceID)
        return (windowID, workspaceID, panelID)
    }

    func scopedWebPanelTarget(
        workspaceID: UUID,
        panelID: UUID,
        webState: WebPanelState
    ) throws -> (workspaceID: UUID, panelID: UUID, webState: WebPanelState) {
        try enforceWorkspaceAutomationAccess(workspaceID)
        return (workspaceID, panelID, webState)
    }

    func split(_ orientation: SplitOrientation, args: [String: AutomationJSONValue]) throws -> AppControlActionOutcome {
        try splitInDirection(orientation == .horizontal ? .right : .down, args: args)
    }

    func splitWithProfile(direction: SlotSplitDirection, args: [String: AutomationJSONValue]) throws -> AppControlActionOutcome {
        try splitInDirection(direction, args: args, profileBinding: profileBinding(args: args))
    }

    func splitInDirection(
        _ direction: SlotSplitDirection,
        args: [String: AutomationJSONValue],
        profileBinding: TerminalProfileBinding? = nil
    ) throws -> AppControlActionOutcome {
        let target = try resolveTerminalActionTarget(args: args, forLaunch: false)
        let activate = try optionalBooleanParameter("activate", args: args, defaultValue: true)
        let store = try requiredStore()
        guard let tabBeforeSplit = store.state.workspacesByID[target.workspaceID]?.tab(id: target.tabID) else {
            throw AutomationSocketError.invalidPayload("tabID does not exist")
        }
        let previousPanelIDs = Set(tabBeforeSplit.panels.keys)

        guard terminalRuntimeRegistry.sendSplitAction(
            workspaceID: target.workspaceID,
            action: .splitPanel(
                workspaceID: target.workspaceID, tabID: target.tabID, panelID: target.panelID,
                direction: direction, profileBinding: profileBinding, activate: activate
            )
        ) else {
            return .init(didMutateState: false, result: nil)
        }
        guard let tabAfterSplit = store.state.workspacesByID[target.workspaceID]?.tab(id: target.tabID) else {
            throw AutomationSocketError.internalError(
                "split succeeded but the target tab disappeared"
            )
        }
        let createdPanelIDs = Set(tabAfterSplit.panels.keys).subtracting(previousPanelIDs)
        guard createdPanelIDs.count == 1,
              let panelID = createdPanelIDs.first,
              case .terminal = tabAfterSplit.panels[panelID] else {
            throw AutomationSocketError.internalError(
                "split succeeded without exactly one new terminal panel"
            )
        }

        return .init(
            didMutateState: true,
            result: [
                "workspaceID": .string(target.workspaceID.uuidString),
                "tabID": .string(target.tabID.uuidString),
                "panelID": .string(panelID.uuidString),
            ]
        )
    }

    func focusSlot(_ direction: SlotFocusDirection, args: [String: AutomationJSONValue]) throws -> AppControlActionOutcome {
        .init(
            didMutateState: try requiredStore().sendNavigation(.focusSlot(workspaceID: try resolveWorkspaceID(args: args), direction: direction)),
            result: nil
        )
    }

    func resizeSplit(_ direction: SplitResizeDirection, args: [String: AutomationJSONValue]) throws -> AppControlActionOutcome {
        .init(
            didMutateState: try requiredStore().send(
                .resizeFocusedSlotSplit(
                    workspaceID: try resolveWorkspaceID(args: args),
                    direction: direction,
                    amount: max(args.intValue("amount") ?? 1, 1)
                )
            ),
            result: nil
        )
    }

    func browserZoomAction(
        action: BrowserZoomAction,
        args: [String: AutomationJSONValue]
    ) throws -> AppControlActionOutcome {
        let target = try resolveBrowserTarget(payload: args)
        let didMutate: Bool
        switch action {
        case .increase:
            didMutate = try requiredStore().send(.increaseBrowserPanelPageZoom(panelID: target.panelID))
        case .decrease:
            didMutate = try requiredStore().send(.decreaseBrowserPanelPageZoom(panelID: target.panelID))
        case .reset:
            didMutate = try requiredStore().send(.resetBrowserPanelPageZoom(panelID: target.panelID))
        }
        return .init(didMutateState: didMutate, result: nil)
    }

    func setScratchpadContent(args: [String: AutomationJSONValue]) throws -> AppControlActionOutcome {
        let store = try requiredStore()
        guard let sessionID = normalizedOptionalText(args.stringValue("sessionID")) else {
            throw AutomationSocketError.invalidPayload("sessionID is required")
        }
        try enforceWorkspaceAutomationAccessForSession(sessionID)
        let documentID = try scratchpadDocumentID(args: args)
        let createPolicy = try scratchpadCreatePolicy(args: args)
        guard documentID == nil || createPolicy == .reuse else {
            throw AutomationSocketError.invalidPayload(ScratchpadPanelError.incompatibleDocumentSelector.localizedDescription)
        }
        if createPolicy != .additional {
            _ = try sessionScratchpadTarget(sessionID: sessionID, documentID: documentID)
        }
        let content = try scratchpadContent(args: args, sessionID: sessionID)

        let outcome: ScratchpadPanelSetContentOutcome
        do {
            outcome = try store.setScratchpadContentForSession(
                request: ScratchpadPanelSetContentRequest(
                    sessionID: sessionID,
                    title: normalizedOptionalText(args.stringValue("title")),
                    content: content,
                    expectedRevision: args.intValue("expectedRevision"),
                    createPolicy: createPolicy,
                    documentID: documentID,
                    purpose: args.stringValue("purpose")
                ),
                sessionRuntimeStore: sessionRuntimeStore,
                documentStore: scratchpadDocumentStore
            )
        } catch let error as ScratchpadDocumentStoreError {
            throw AutomationSocketError.invalidPayload(error.localizedDescription)
        } catch let error as ScratchpadPanelError {
            throw AutomationSocketError.invalidPayload(error.localizedDescription)
        }

        return .init(
            didMutateState: true,
            result: [
                "windowID": .string(outcome.windowID.uuidString),
                "workspaceID": .string(outcome.workspaceID.uuidString),
                "panelID": .string(outcome.panelID.uuidString),
                "documentID": .string(outcome.documentID.uuidString),
                "revision": .int(outcome.revision),
                "created": .bool(outcome.created),
            ]
        )
    }

    func patchScratchpadContent(args: [String: AutomationJSONValue]) throws -> AppControlActionOutcome {
        let store = try requiredStore()
        guard let sessionID = normalizedOptionalText(args.stringValue("sessionID")) else {
            throw AutomationSocketError.invalidPayload("sessionID is required")
        }
        try enforceWorkspaceAutomationAccessForSession(sessionID)
        let documentID = try scratchpadDocumentID(args: args)
        _ = try sessionScratchpadTarget(sessionID: sessionID, documentID: documentID)
        guard let patch = args.stringValue("patch") else {
            throw AutomationSocketError.invalidPayload("patch is required")
        }
        guard patch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw AutomationSocketError.invalidPayload("patch must be non-empty JSON")
        }
        guard let expectedRevision = args.intValue("expectedRevision") else {
            throw AutomationSocketError.invalidPayload("expectedRevision is required")
        }

        let outcome: ScratchpadPanelPatchContentOutcome
        do {
            outcome = try store.patchScratchpadContentForSession(
                request: ScratchpadPanelPatchContentRequest(
                    sessionID: sessionID,
                    patch: patch,
                    expectedRevision: expectedRevision,
                    documentID: documentID
                ),
                sessionRuntimeStore: sessionRuntimeStore,
                documentStore: scratchpadDocumentStore
            )
        } catch let error as ScratchpadDocumentStoreError {
            throw AutomationSocketError.invalidPayload(error.localizedDescription)
        } catch let error as ScratchpadPanelError {
            throw AutomationSocketError.invalidPayload(error.localizedDescription)
        }

        return .init(
            didMutateState: true,
            result: [
                "windowID": .string(outcome.windowID.uuidString),
                "workspaceID": .string(outcome.workspaceID.uuidString),
                "panelID": .string(outcome.panelID.uuidString),
                "documentID": .string(outcome.documentID.uuidString),
                "previousRevision": .int(outcome.previousRevision),
                "revision": .int(outcome.revision),
                "appliedEdits": .int(outcome.appliedEditCount),
                "created": .bool(outcome.created),
            ]
        )
    }

    func rebindScratchpad(args: [String: AutomationJSONValue]) throws -> AppControlActionOutcome {
        let store = try requiredStore()
        guard let targetSessionID = normalizedOptionalText(args.stringValue("sessionID")) else {
            throw AutomationSocketError.invalidPayload("sessionID is required")
        }
        let target = try resolveScratchpadTarget(payload: args)
        try enforceWorkspaceAutomationAccessForSession(targetSessionID)

        let outcome: ScratchpadPanelRebindOutcome
        do {
            outcome = try store.rebindScratchpadPanel(
                panelID: target.panelID,
                toSessionID: targetSessionID,
                sessionRuntimeStore: sessionRuntimeStore,
                documentStore: scratchpadDocumentStore
            )
        } catch let error as ScratchpadDocumentStoreError {
            throw AutomationSocketError.invalidPayload(error.localizedDescription)
        } catch let error as ScratchpadPanelError {
            throw AutomationSocketError.invalidPayload(error.localizedDescription)
        }

        return .init(
            didMutateState: true,
            result: [
                "windowID": .string(outcome.windowID.uuidString),
                "workspaceID": .string(outcome.workspaceID.uuidString),
                "panelID": .string(outcome.panelID.uuidString),
                "documentID": .string(outcome.documentID.uuidString),
                "revision": .int(outcome.revision),
                "sessionID": .string(outcome.sessionID),
            ]
        )
    }

    func exportScratchpad(args: [String: AutomationJSONValue]) throws -> AppControlActionOutcome {
        let target = try resolveScratchpadExportTarget(payload: args)
        guard let scratchpad = target.webState.scratchpad else {
            throw AutomationSocketError.invalidPayload("Scratchpad panel has no document")
        }

        let export: ScratchpadDocumentExportOutcome
        do {
            export = try ScratchpadDocumentExporter.exportToDefaultLocation(
                documentID: scratchpad.documentID,
                documentStore: scratchpadDocumentStore
            )
        } catch let error as ScratchpadDocumentStoreError {
            throw AutomationSocketError.invalidPayload(error.localizedDescription)
        } catch {
            throw AutomationSocketError.invalidPayload("could not export Scratchpad: \(error.localizedDescription)")
        }

        return .init(
            didMutateState: false,
            result: [
                "workspaceID": .string(target.workspaceID.uuidString),
                "panelID": .string(target.panelID.uuidString),
                "filePath": .string(export.fileURL.path),
                "documentID": .string(export.documentID.uuidString),
                "revision": .int(export.revision),
                "title": export.title.map { .string($0) } ?? .null,
            ]
        )
    }

    func scratchpadSessionID(args: [String: AutomationJSONValue]) throws -> String {
        guard let sessionID = normalizedOptionalText(args.stringValue("sessionID")) else {
            throw AutomationSocketError.invalidPayload("sessionID is required")
        }
        try enforceWorkspaceAutomationAccessForSession(sessionID)
        return sessionID
    }

    func scratchpadDocumentID(args: [String: AutomationJSONValue], required: Bool = false) throws -> UUID? {
        guard let value = args["documentID"] else {
            if required { throw AutomationSocketError.invalidPayload("documentID is required") }
            return nil
        }
        guard case .string(let rawValue) = value, let documentID = UUID(uuidString: rawValue) else {
            throw AutomationSocketError.invalidPayload("documentID must be a UUID")
        }
        return documentID
    }

    func sessionScratchpadTarget(
        sessionID: String,
        documentID: UUID? = nil,
        panelID: UUID? = nil
    ) throws -> ScratchpadPanelReference? {
        try enforceWorkspaceAutomationAccessForSession(sessionID)
        let store = try requiredStore()
        do {
            let target: ScratchpadPanelReference?
            if let panelID {
                guard let panel = store.linkedScratchpadPanels(sessionID: sessionID).first(where: { $0.panelID == panelID }),
                      documentID == nil || panel.documentID == documentID else {
                    throw AutomationSocketError.invalidPayload("panelID does not match a bound sessionID Scratchpad")
                }
                target = panel
            } else {
                target = try store.resolveSessionScratchpad(sessionID: sessionID, documentID: documentID)
            }
            if let target {
                try enforceWorkspaceAutomationAccess(target.workspaceID)
                guard target.webState.scratchpad?.sessionLink?.sourcePanelID
                    == sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID)?.panelID else {
                    throw ScratchpadPanelError.documentNotLinkedToSession(target.documentID, sessionID)
                }
            }
            return target
        } catch let error as ScratchpadPanelError {
            throw AutomationSocketError.invalidPayload(error.localizedDescription)
        }
    }

    func manageScratchpad(action: AppControlActionID, args: [String: AutomationJSONValue]) throws -> AppControlActionOutcome {
        let sessionID = try scratchpadSessionID(args: args)
        let documentID = try scratchpadDocumentID(args: args, required: true)
        guard let target = try sessionScratchpadTarget(sessionID: sessionID, documentID: documentID) else {
            throw AutomationSocketError.invalidPayload("sessionID has no linked Scratchpad panel")
        }
        let store = try requiredStore()
        do {
            switch action {
            case .panelScratchpadUnbind:
                let outcome = try store.unbindScratchpadPanel(panelID: target.panelID, documentStore: scratchpadDocumentStore)
                return .init(didMutateState: true, result: [
                    "windowID": .string(outcome.windowID.uuidString),
                    "workspaceID": .string(outcome.workspaceID.uuidString),
                    "panelID": .string(outcome.panelID.uuidString),
                    "documentID": .string(outcome.documentID.uuidString),
                    "revision": .int(outcome.revision), "sessionID": .null,
                ])
            case .panelScratchpadMakeDefault:
                try store.makeScratchpadDefault(panelID: target.panelID, sessionRuntimeStore: sessionRuntimeStore)
            case .panelScratchpadUpdateMetadata:
                guard args.stringValue("title") != nil || args.stringValue("purpose") != nil else {
                    throw AutomationSocketError.invalidPayload("title or purpose is required")
                }
                try store.updateScratchpadMetadata(
                    panelID: target.panelID, title: args.stringValue("title"), purpose: args.stringValue("purpose"),
                    expectedRevision: args.intValue("expectedRevision"), documentStore: scratchpadDocumentStore
                )
            default:
                throw AutomationSocketError.invalidPayload("unsupported Scratchpad management action")
            }
            return .init(didMutateState: true, result: try scratchpadLookupSnapshot(sessionID: sessionID, target: target))
        } catch let error as ScratchpadPanelError {
            throw AutomationSocketError.invalidPayload(error.localizedDescription)
        } catch let error as ScratchpadDocumentStoreError {
            throw AutomationSocketError.invalidPayload(error.localizedDescription)
        }
    }

    func scratchpadContent(args: [String: AutomationJSONValue], sessionID: String) throws -> String {
        let inlineContent = args.stringValue("content")
        let filePath = normalizedOptionalText(args.stringValue("filePath"))

        if inlineContent != nil, filePath != nil {
            throw AutomationSocketError.invalidPayload("provide either filePath or content, not both")
        }
        if let inlineContent {
            return inlineContent
        }
        guard let filePath else {
            throw AutomationSocketError.invalidPayload("filePath or content is required")
        }

        let resolvedURL = resolvedScratchpadContentFileURL(filePath, sessionID: sessionID)
        do {
            return try String(contentsOf: resolvedURL, encoding: .utf8)
        } catch {
            throw AutomationSocketError.invalidPayload("could not read filePath: \(error.localizedDescription)")
        }
    }

    func scratchpadCreatePolicy(args: [String: AutomationJSONValue]) throws -> ScratchpadPanelCreatePolicy {
        guard let rawValue = normalizedOptionalText(args.stringValue("createPolicy")) else {
            return .reuse
        }
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let policy = ScratchpadPanelCreatePolicy(rawValue: normalized) else {
            throw AutomationSocketError.invalidPayload("createPolicy must be one of: reuse, new, additional")
        }
        return policy
    }

    func resolvedScratchpadContentFileURL(_ filePath: String, sessionID: String) -> URL {
        let expanded = (filePath as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }

        let basePath = sessionRuntimeStore
            .sessionRegistry
            .activeSession(sessionID: sessionID)?
            .cwd
        let baseURL = basePath.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        return baseURL.appendingPathComponent(expanded).standardizedFileURL
    }

    func requireTextParameter(_ name: String, args: [String: AutomationJSONValue]) throws -> String {
        guard let value = normalizedOptionalText(args.stringValue(name)) else {
            throw AutomationSocketError.invalidPayload("\(name) is required")
        }
        return value
    }

    func panelCloseError(
        _ reason: FocusedPanelCommandController.CloseRejectionReason
    ) -> AutomationSocketError {
        switch reason {
        case .runningTerminal(let command):
            var message = "panel.close requires terminateRunningProcess=true because a process is still running"
            if let command {
                message += "; detected command: \(command)"
            }
            return .confirmationRequired(message)
        case .dirtyLocalDocument(let displayName):
            return .confirmationRequired(
                "panel.close cannot discard unsaved changes in \"\(displayName)\" from automation; save or discard the draft first"
            )
        case .terminalAssessmentUnavailable:
            return .closeBlocked(
                "panel.close could not determine whether the terminal has a running process; retry when the runtime is available or pass terminateRunningProcess=true"
            )
        case .localDocumentSaveInProgress(let displayName):
            return .closeBlocked(
                "panel.close cannot close \"\(displayName)\" while a document save is in progress"
            )
        }
    }

    func agentLaunchEnvironment(args: [String: AutomationJSONValue]) throws -> [String: String] {
        var environment: [String: String] = [:]
        try recordEnvironmentObject(args.object("environment"), into: &environment)
        try recordEnvironmentObject(args.object("env"), into: &environment)

        for (key, value) in args where key.hasPrefix("env.") {
            let environmentKey = String(key.dropFirst("env.".count))
            guard environmentKey.isEmpty == false else {
                throw AutomationSocketError.invalidPayload("env. keys must include an environment variable name")
            }
            guard environment[environmentKey] == nil else {
                throw AutomationSocketError.invalidPayload("duplicate environment variable: \(environmentKey)")
            }
            guard case .string(let environmentValue) = value else {
                throw AutomationSocketError.invalidPayload("env.\(environmentKey) must be a string")
            }
            environment[environmentKey] = environmentValue
        }

        return environment
    }

    func agentLaunchInitialCommands(args: [String: AutomationJSONValue]) throws -> [String] {
        try agentLaunchStringArray("initialCommands", args: args)
    }

    func agentLaunchForkSource(args: [String: AutomationJSONValue]) throws -> String? {
        guard let value = args["forkFromSessionID"] else { return nil }
        guard case .string(let sourceID) = value, !sourceID.isEmpty else {
            throw AutomationSocketError.invalidPayload("forkFromSessionID must be a non-empty managed session ID")
        }
        guard let source = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sourceID) else {
            throw AutomationSocketError.invalidPayload("forkFromSessionID must identify an active managed session")
        }
        try enforceWorkspaceAutomationAccess(source.workspaceID)
        return sourceID
    }

    func agentLaunchStringArray(_ parameter: String, args: [String: AutomationJSONValue]) throws -> [String] {
        guard let value = args[parameter] else {
            return []
        }
        switch value {
        case .string(let command):
            return [command]
        case .array(let values):
            return try values.enumerated().map { index, value in
                guard case .string(let command) = value else {
                    throw AutomationSocketError.invalidPayload(
                        "\(parameter)[\(index)] must be a string"
                    )
                }
                return command
            }
        default:
            throw AutomationSocketError.invalidPayload("\(parameter) must be a string or string array")
        }
    }

    func recordEnvironmentObject(
        _ object: [String: AutomationJSONValue]?,
        into environment: inout [String: String]
    ) throws {
        guard let object else { return }
        for (key, value) in object {
            guard environment[key] == nil else {
                throw AutomationSocketError.invalidPayload("duplicate environment variable: \(key)")
            }
            guard case .string(let environmentValue) = value else {
                throw AutomationSocketError.invalidPayload("environment values must be strings")
            }
            environment[key] = environmentValue
        }
    }

    func resolveRequiredIndex(
        name: String,
        args: [String: AutomationJSONValue],
        upperBound: Int,
        missingMessage: String
    ) throws -> Int {
        guard let index = args.intValue(name) else {
            throw AutomationSocketError.invalidPayload(missingMessage)
        }
        guard index > 0 else {
            throw AutomationSocketError.invalidPayload("\(name) must be greater than zero")
        }
        guard index <= upperBound else {
            throw AutomationSocketError.invalidPayload("\(name) does not exist")
        }
        return index
    }

    func profileBinding(args: [String: AutomationJSONValue]) throws -> TerminalProfileBinding {
        guard let profileID = normalizedOptionalText(args.stringValue("profileID")) else {
            throw AutomationSocketError.invalidPayload("profileID is required")
        }
        return TerminalProfileBinding(profileID: profileID)
    }

    func webPanelPlacement(args: [String: AutomationJSONValue]) throws -> WebPanelPlacement {
        guard let rawValue = normalizedOptionalText(args.stringValue("placement")) else {
            return .rightPanel
        }
        guard let placement = WebPanelPlacement(rawValue: rawValue) else {
            throw AutomationSocketError.invalidPayload("placement must be one of: rightPanel, newTab, splitRight")
        }
        return placement
    }

    func resolveOptionalWindowID(args: [String: AutomationJSONValue]) throws -> UUID? {
        guard let rawWindowID = args.stringValue("windowID") else {
            return nil
        }
        guard let windowID = UUID(uuidString: rawWindowID) else {
            throw AutomationSocketError.invalidPayload("windowID must be a UUID")
        }
        guard try requiredStore().state.window(id: windowID) != nil else {
            throw AutomationSocketError.invalidPayload("windowID does not exist")
        }
        return windowID
    }

    func resolveWorkspaceID(args: [String: AutomationJSONValue]) throws -> UUID {
        let workspaceID = try resolveWorkspaceSelection(args: args).workspaceID
        try enforceWorkspaceAutomationAccess(workspaceID)
        return workspaceID
    }

    /// Like `resolveWorkspaceID(args:)`, but a managed agent that names no
    /// workspace or window means its own workspace rather than whichever one
    /// the user has selected. A caller that identifies a session Toastty no
    /// longer runs must name the workspace, so it cannot land on the
    /// selection by accident.
    func resolveWorkspaceIDDefaultingToCallerSession(args: [String: AutomationJSONValue]) throws -> UUID {
        guard args.stringValue("workspaceID") == nil, args.stringValue("windowID") == nil else {
            return try resolveWorkspaceID(args: args)
        }
        if let callerWorkspaceID = callerManagedSession()?.workspaceID,
           try requiredStore().state.workspacesByID[callerWorkspaceID] != nil {
            try enforceWorkspaceAutomationAccess(callerWorkspaceID)
            return callerWorkspaceID
        }
        if requestContext().callerSessionID != nil {
            throw AutomationSocketError.invalidPayload(
                "workspaceID is required: the calling session is not an active managed agent"
            )
        }
        return try resolveWorkspaceID(args: args)
    }

    func resolveWorkspaceTabID(
        args: [String: AutomationJSONValue],
        workspaceID: UUID,
        allowSelectedTabFallback: Bool
    ) throws -> UUID {
        let store = try requiredStore()
        guard let workspace = store.state.workspacesByID[workspaceID] else {
            throw AutomationSocketError.invalidPayload("workspaceID does not exist")
        }

        if let rawTabID = args.stringValue("tabID") {
            guard let tabID = UUID(uuidString: rawTabID) else {
                throw AutomationSocketError.invalidPayload("tabID must be a UUID")
            }
            guard workspace.tabsByID[tabID] != nil else {
                throw AutomationSocketError.invalidPayload("tabID does not exist")
            }
            return tabID
        }

        if let index = args.intValue("index") {
            guard index > 0 else {
                throw AutomationSocketError.invalidPayload("index must be greater than zero")
            }
            guard index <= workspace.tabIDs.count else {
                throw AutomationSocketError.invalidPayload("index does not exist")
            }
            return workspace.tabIDs[index - 1]
        }

        if allowSelectedTabFallback, let selectedTabID = workspace.resolvedSelectedTabID {
            return selectedTabID
        }

        throw AutomationSocketError.invalidPayload("index or tabID is required")
    }

    func resolveWindowID(args: [String: AutomationJSONValue]) throws -> UUID {
        let store = try requiredStore()
        if let rawWindowID = args.stringValue("windowID") {
            guard let windowID = UUID(uuidString: rawWindowID) else {
                throw AutomationSocketError.invalidPayload("windowID must be a UUID")
            }
            guard store.state.window(id: windowID) != nil else {
                throw AutomationSocketError.invalidPayload("windowID does not exist")
            }
            return windowID
        }

        if store.state.windows.count == 1, let windowID = store.state.windows.first?.id {
            return windowID
        }

        if store.state.windows.isEmpty {
            throw AutomationSocketError.invalidPayload("no window is available")
        }

        throw AutomationSocketError.invalidPayload("windowID is required when multiple windows exist")
    }

    func resolveTerminalTarget(payload: [String: AutomationJSONValue]) throws -> (windowID: UUID, workspaceID: UUID, panelID: UUID) {
        let store = try requiredStore()
        if let rawPanelID = payload.stringValue("panelID") {
            guard let panelID = UUID(uuidString: rawPanelID) else {
                throw AutomationSocketError.invalidPayload("panelID must be a UUID")
            }
            guard let location = locatePanel(panelID) else {
                throw AutomationSocketError.invalidPayload("panelID does not exist")
            }
            guard let workspace = store.state.workspacesByID[location.workspaceID],
                  let panelState = workspace.panelState(for: panelID),
                  case .terminal = panelState else {
                throw AutomationSocketError.invalidPayload("panelID is not a terminal panel")
            }
            return try scopedTerminalTarget(
                windowID: location.windowID,
                workspaceID: location.workspaceID,
                panelID: panelID
            )
        }

        let selection = try resolveWorkspaceSelection(args: payload)
        let workspaceID = selection.workspaceID
        let workspace = selection.workspace
        if let focusedPanelID = workspace.focusedPanelID,
           let panelState = workspace.panels[focusedPanelID],
           case .terminal = panelState {
            return try scopedTerminalTarget(
                windowID: selection.windowID,
                workspaceID: workspaceID,
                panelID: focusedPanelID
            )
        }
        for leaf in workspace.layoutTree.allSlotInfos {
            let panelID = leaf.panelID
            if let panelState = workspace.panels[panelID], case .terminal = panelState {
                return try scopedTerminalTarget(
                    windowID: selection.windowID,
                    workspaceID: workspaceID,
                    panelID: panelID
                )
            }
        }
        throw AutomationSocketError.invalidPayload("workspace has no terminal panel to target")
    }

    func resolveLocalDocumentTarget(
        payload: [String: AutomationJSONValue]
    ) throws -> (workspaceID: UUID, panelID: UUID, webState: WebPanelState) {
        let store = try requiredStore()
        if let rawPanelID = payload.stringValue("panelID") {
            guard let panelID = UUID(uuidString: rawPanelID) else {
                throw AutomationSocketError.invalidPayload("panelID must be a UUID")
            }
            guard let location = locatePanel(panelID) else {
                throw AutomationSocketError.invalidPayload("panelID does not exist")
            }
            guard let workspace = store.state.workspacesByID[location.workspaceID],
                  let panelState = workspace.panelState(for: panelID),
                  case .web(let webState) = panelState,
                  webState.definition == .localDocument else {
                throw AutomationSocketError.invalidPayload("panelID is not a local document panel")
            }
            return try scopedWebPanelTarget(
                workspaceID: location.workspaceID,
                panelID: panelID,
                webState: webState
            )
        }

        let workspaceID = try resolveWorkspaceID(args: payload)
        guard let workspace = store.state.workspacesByID[workspaceID] else {
            throw AutomationSocketError.invalidPayload("workspaceID does not exist")
        }
        if let focusedPanelID = workspace.focusedPanelID,
           let panelState = workspace.panels[focusedPanelID],
           case .web(let webState) = panelState,
           webState.definition == .localDocument {
            return try scopedWebPanelTarget(
                workspaceID: workspaceID,
                panelID: focusedPanelID,
                webState: webState
            )
        }
        if let focusedPanelID = workspace.rightAuxPanel.focusedPanelID,
           case .web(let webState)? = workspace.rightAuxPanel.panelState(for: focusedPanelID),
           webState.definition == .localDocument {
            return try scopedWebPanelTarget(
                workspaceID: workspaceID,
                panelID: focusedPanelID,
                webState: webState
            )
        }
        if let activePanelID = workspace.rightAuxPanel.activePanelID,
           case .web(let webState)? = workspace.rightAuxPanel.panelState(for: activePanelID),
           webState.definition == .localDocument {
            return try scopedWebPanelTarget(
                workspaceID: workspaceID,
                panelID: activePanelID,
                webState: webState
            )
        }
        for leaf in workspace.layoutTree.allSlotInfos {
            let panelID = leaf.panelID
            guard let panelState = workspace.panels[panelID],
                  case .web(let webState) = panelState,
                  webState.definition == .localDocument else {
                continue
            }
            return try scopedWebPanelTarget(
                workspaceID: workspaceID,
                panelID: panelID,
                webState: webState
            )
        }
        throw AutomationSocketError.invalidPayload("workspace has no local document panel to target")
    }

    func resolveBrowserTarget(
        payload: [String: AutomationJSONValue]
    ) throws -> (workspaceID: UUID, panelID: UUID, webState: WebPanelState) {
        guard let resolved = try resolveBrowserTargetIfPresent(payload: payload) else {
            throw AutomationSocketError.invalidPayload(payload.stringValue("panelID") == nil
                ? "workspace has no browser panel to target"
                : "panelID is not a browser panel")
        }
        return resolved
    }

    /// A missing browser can be a reason to create one, but bad selectors
    /// and access denials must still be propagated to the caller.
    private func resolveBrowserTargetIfPresent(
        payload: [String: AutomationJSONValue]
    ) throws -> (workspaceID: UUID, panelID: UUID, webState: WebPanelState)? {
        let store = try requiredStore()
        if let rawPanelID = payload.stringValue("panelID") {
            guard let panelID = UUID(uuidString: rawPanelID) else {
                throw AutomationSocketError.invalidPayload("panelID must be a UUID")
            }
            guard let location = locatePanel(panelID) else {
                throw AutomationSocketError.invalidPayload("panelID does not exist")
            }
            guard let workspace = store.state.workspacesByID[location.workspaceID],
                  let panelState = workspace.panelState(for: panelID),
                  case .web(let webState) = panelState,
                  webState.definition == .browser else {
                return nil
            }
            return try scopedWebPanelTarget(
                workspaceID: location.workspaceID,
                panelID: panelID,
                webState: webState
            )
        }

        let workspaceID = try resolveWorkspaceID(args: payload)
        guard let workspace = store.state.workspacesByID[workspaceID] else {
            throw AutomationSocketError.invalidPayload("workspaceID does not exist")
        }
        if let focusedPanelID = workspace.focusedPanelID,
           let panelState = workspace.panels[focusedPanelID],
           case .web(let webState) = panelState,
           webState.definition == .browser {
            return try scopedWebPanelTarget(
                workspaceID: workspaceID,
                panelID: focusedPanelID,
                webState: webState
            )
        }
        if let focusedPanelID = workspace.rightAuxPanel.focusedPanelID,
           case .web(let webState)? = workspace.rightAuxPanel.panelState(for: focusedPanelID),
           webState.definition == .browser {
            return try scopedWebPanelTarget(
                workspaceID: workspaceID,
                panelID: focusedPanelID,
                webState: webState
            )
        }
        if let activePanelID = workspace.rightAuxPanel.activePanelID,
           case .web(let webState)? = workspace.rightAuxPanel.panelState(for: activePanelID),
           webState.definition == .browser {
            return try scopedWebPanelTarget(
                workspaceID: workspaceID,
                panelID: activePanelID,
                webState: webState
            )
        }
        for leaf in workspace.layoutTree.allSlotInfos {
            let panelID = leaf.panelID
            guard let panelState = workspace.panels[panelID],
                  case .web(let webState) = panelState,
                  webState.definition == .browser else {
                continue
            }
            return try scopedWebPanelTarget(
                workspaceID: workspaceID,
                panelID: panelID,
                webState: webState
            )
        }
        return nil
    }

    func resolveScratchpadTarget(
        payload: [String: AutomationJSONValue]
    ) throws -> (workspaceID: UUID, panelID: UUID, webState: WebPanelState) {
        let store = try requiredStore()
        if let rawPanelID = payload.stringValue("panelID") {
            guard let panelID = UUID(uuidString: rawPanelID) else {
                throw AutomationSocketError.invalidPayload("panelID must be a UUID")
            }
            guard let location = locatePanel(panelID) else {
                throw AutomationSocketError.invalidPayload("panelID does not exist")
            }
            guard let workspace = store.state.workspacesByID[location.workspaceID],
                  let panelState = workspace.panelState(for: panelID),
                  case .web(let webState) = panelState,
                  webState.definition == .scratchpad else {
                throw AutomationSocketError.invalidPayload("panelID is not a Scratchpad panel")
            }
            return try scopedWebPanelTarget(
                workspaceID: location.workspaceID,
                panelID: panelID,
                webState: webState
            )
        }

        let workspaceID = try resolveWorkspaceID(args: payload)
        guard let workspace = store.state.workspacesByID[workspaceID] else {
            throw AutomationSocketError.invalidPayload("workspaceID does not exist")
        }
        if let focusedPanelID = workspace.focusedPanelID,
           let panelState = workspace.panels[focusedPanelID],
           case .web(let webState) = panelState,
           webState.definition == .scratchpad {
            return try scopedWebPanelTarget(
                workspaceID: workspaceID,
                panelID: focusedPanelID,
                webState: webState
            )
        }
        if let focusedPanelID = workspace.rightAuxPanel.focusedPanelID,
           case .web(let webState)? = workspace.rightAuxPanel.panelState(for: focusedPanelID),
           webState.definition == .scratchpad {
            return try scopedWebPanelTarget(
                workspaceID: workspaceID,
                panelID: focusedPanelID,
                webState: webState
            )
        }
        if let activePanelID = workspace.rightAuxPanel.activePanelID,
           case .web(let webState)? = workspace.rightAuxPanel.panelState(for: activePanelID),
           webState.definition == .scratchpad {
            return try scopedWebPanelTarget(
                workspaceID: workspaceID,
                panelID: activePanelID,
                webState: webState
            )
        }
        for rightAuxTab in workspace.rightAuxPanel.orderedTabs {
            guard case .web(let webState) = rightAuxTab.panelState,
                  webState.definition == .scratchpad else {
                continue
            }
            return try scopedWebPanelTarget(
                workspaceID: workspaceID,
                panelID: rightAuxTab.panelID,
                webState: webState
            )
        }
        for leaf in workspace.layoutTree.allSlotInfos {
            let panelID = leaf.panelID
            guard let panelState = workspace.panels[panelID],
                  case .web(let webState) = panelState,
                  webState.definition == .scratchpad else {
                continue
            }
            return try scopedWebPanelTarget(
                workspaceID: workspaceID,
                panelID: panelID,
                webState: webState
            )
        }
        throw AutomationSocketError.invalidPayload("workspace has no Scratchpad panel to target")
    }

    func resolveScratchpadExportTarget(
        payload: [String: AutomationJSONValue]
    ) throws -> (workspaceID: UUID, panelID: UUID, webState: WebPanelState) {
        if payload["sessionID"] != nil {
            let sessionID = try scratchpadSessionID(args: payload)
            let documentID = try scratchpadDocumentID(args: payload)
            var selectedPanelID: UUID?
            if let value = payload["panelID"] {
                guard case .string(let rawValue) = value, let panelID = UUID(uuidString: rawValue) else {
                    throw AutomationSocketError.invalidPayload("panelID must be a UUID")
                }
                selectedPanelID = panelID
            }
            guard let target = try sessionScratchpadTarget(sessionID: sessionID, documentID: documentID, panelID: selectedPanelID) else {
                throw AutomationSocketError.invalidPayload("sessionID has no linked Scratchpad panel")
            }
            if let rawWindowID = payload.stringValue("windowID") {
                guard let windowID = UUID(uuidString: rawWindowID) else {
                    throw AutomationSocketError.invalidPayload("windowID must be a UUID")
                }
                guard target.windowID == windowID else {
                    throw AutomationSocketError.invalidPayload("sessionID Scratchpad does not belong to windowID")
                }
            }
            if let rawWorkspaceID = payload.stringValue("workspaceID") {
                guard let workspaceID = UUID(uuidString: rawWorkspaceID) else {
                    throw AutomationSocketError.invalidPayload("workspaceID must be a UUID")
                }
                guard target.workspaceID == workspaceID else {
                    throw AutomationSocketError.invalidPayload("sessionID Scratchpad does not belong to workspaceID")
                }
            }
            return (target.workspaceID, target.panelID, target.webState)
        }
        guard payload["documentID"] == nil else {
            throw AutomationSocketError.invalidPayload("documentID requires sessionID")
        }
        return try resolveScratchpadTarget(payload: payload)
    }

    func terminalStateSnapshot(
        windowID: UUID,
        workspaceID: UUID,
        panelID: UUID
    ) throws -> [String: AutomationJSONValue] {
        let store = try requiredStore()
        guard let workspace = store.state.workspacesByID[workspaceID] else {
            throw AutomationSocketError.invalidPayload("workspaceID does not exist")
        }
        guard let panelState = workspace.panelState(for: panelID),
              case .terminal(let terminalState) = panelState else {
            throw AutomationSocketError.invalidPayload("panelID is not a terminal panel")
        }
        return [
            "windowID": .string(windowID.uuidString),
            "workspaceID": .string(workspaceID.uuidString),
            "tabID": workspace.tabID(containingPanelID: panelID).map { .string($0.uuidString) } ?? .null,
            "panelID": .string(panelID.uuidString),
            "title": .string(currentTerminalTitle(panelID: panelID, terminalState: terminalState)),
            "cwd": .string(terminalState.cwd),
            "shell": .string(terminalState.shell),
            "profileID": terminalState.profileBinding.map { .string($0.profileID) } ?? .null,
        ]
    }

    func localDocumentPanelStateSnapshot(
        workspaceID: UUID,
        panelID: UUID,
        webState: WebPanelState,
        runtimeState: LocalDocumentPanelRuntimeAutomationState
    ) -> [String: AutomationJSONValue] {
        var result: [String: AutomationJSONValue] = [
            "workspaceID": .string(workspaceID.uuidString),
            "panelID": .string(panelID.uuidString),
            "stateTitle": .string(webState.title),
            "stateFilePath": webState.localDocument?.filePath.map { .string($0) } ?? .null,
            "stateFormat": webState.localDocument.map { .string($0.format.rawValue) } ?? .null,
            "hostLifecycleState": .string(runtimeState.lifecycleState.automationLabel),
            "hostAttachmentID": runtimeState.lifecycleState.attachmentToken.map { .string($0.rawValue.uuidString) } ?? .null,
            "currentTheme": .string(runtimeState.currentTheme.rawValue),
            "hasCurrentBootstrap": .bool(runtimeState.currentBootstrap != nil),
            "pendingBootstrapScript": .bool(runtimeState.hasPendingBootstrapScript),
            "currentAssetPath": runtimeState.currentAssetPath.map { .string($0) } ?? .null,
            "searchIsPresented": .bool(runtimeState.searchState?.isPresented == true),
            "searchQuery": runtimeState.searchState.map { .string($0.query) } ?? .null,
            "searchLastMatchFound": runtimeState.searchState?.lastMatchFound.map { .bool($0) } ?? .null,
            "searchFieldFocused": .bool(runtimeState.isSearchFieldFocused),
        ]

        if let bootstrap = runtimeState.currentBootstrap {
            result["bootstrapContractVersion"] = .int(bootstrap.contractVersion)
            result["bootstrapFilePath"] = bootstrap.filePath.map { .string($0) } ?? .null
            result["bootstrapDisplayName"] = .string(bootstrap.displayName)
            result["bootstrapFormat"] = .string(bootstrap.format.rawValue)
            result["bootstrapShouldHighlight"] = .bool(bootstrap.shouldHighlight)
            result["bootstrapContentRevision"] = .int(bootstrap.contentRevision)
            result["bootstrapIsEditing"] = .bool(bootstrap.isEditing)
            result["bootstrapIsDirty"] = .bool(bootstrap.isDirty)
            result["bootstrapHasExternalConflict"] = .bool(bootstrap.hasExternalConflict)
            result["bootstrapIsSaving"] = .bool(bootstrap.isSaving)
            result["bootstrapSaveErrorMessage"] = bootstrap.saveErrorMessage.map { .string($0) } ?? .null
            result["bootstrapTheme"] = .string(bootstrap.theme.rawValue)
            result["bootstrapTextScale"] = .double(bootstrap.textScale)
            result["bootstrapContentLength"] = .int(bootstrap.content.utf8.count)
            result["bootstrapContentSHA256"] = .string(Self.sha256Hex(bootstrap.content))
        } else {
            result["bootstrapContractVersion"] = .null
            result["bootstrapFilePath"] = .null
            result["bootstrapDisplayName"] = .null
            result["bootstrapFormat"] = .null
            result["bootstrapShouldHighlight"] = .null
            result["bootstrapContentRevision"] = .null
            result["bootstrapIsEditing"] = .null
            result["bootstrapIsDirty"] = .null
            result["bootstrapHasExternalConflict"] = .null
            result["bootstrapIsSaving"] = .null
            result["bootstrapSaveErrorMessage"] = .null
            result["bootstrapTheme"] = .null
            result["bootstrapTextScale"] = .null
            result["bootstrapContentLength"] = .null
            result["bootstrapContentSHA256"] = .null
        }

        return result
    }

    func browserPanelStateSnapshot(
        workspaceID: UUID,
        panelID: UUID,
        webState: WebPanelState,
        runtimeState: BrowserPanelRuntimeAutomationState
    ) -> [String: AutomationJSONValue] {
        [
            "workspaceID": .string(workspaceID.uuidString),
            "panelID": .string(panelID.uuidString),
            "stateTitle": .string(webState.title),
            "stateRestorableURL": webState.restorableURL.map { .string($0) } ?? .null,
            "statePageZoom": .double(webState.effectiveBrowserPageZoom),
            "statePageZoomOverride": webState.browserPageZoom.map { .double($0) } ?? .null,
            "hostLifecycleState": .string(runtimeState.lifecycleState.automationLabel),
            "hostAttachmentID": runtimeState.lifecycleState.attachmentToken.map { .string($0.rawValue.uuidString) } ?? .null,
            "runtimePageZoom": .double(runtimeState.pageZoom),
            "observedURL": runtimeState.observedURL.map { .string($0) } ?? .null,
            "title": runtimeState.title.map { .string($0) } ?? .null,
            "isLoading": .bool(runtimeState.isLoading),
            "navigationState": .string(runtimeState.navigationState.rawValue),
            "navigationError": runtimeState.navigationError.map {
                .object(["domain": .string($0.domain), "code": .int($0.code), "message": .string($0.message)])
            } ?? .null,
        ]
    }

    func scratchpadPanelStateSnapshot(
        workspaceID: UUID,
        panelID: UUID,
        webState: WebPanelState,
        runtimeState: ScratchpadPanelRuntimeAutomationState
    ) -> [String: AutomationJSONValue] {
        var result: [String: AutomationJSONValue] = [
            "workspaceID": .string(workspaceID.uuidString),
            "panelID": .string(panelID.uuidString),
            "stateTitle": .string(webState.title),
            "stateDocumentID": webState.scratchpad.map { .string($0.documentID.uuidString) } ?? .null,
            "stateRevision": webState.scratchpad.map { .int($0.revision) } ?? .null,
            "stateSessionID": webState.scratchpad?.sessionLink.map { .string($0.sessionID) } ?? .null,
            "hostLifecycleState": .string(runtimeState.lifecycleState.automationLabel),
            "hostAttachmentID": runtimeState.lifecycleState.attachmentToken.map { .string($0.rawValue.uuidString) } ?? .null,
            "currentTheme": .string(runtimeState.currentTheme.rawValue),
            "runtimeMagnification": .double(runtimeState.magnification),
            "hasCurrentBootstrap": .bool(runtimeState.currentBootstrap != nil),
            "pendingBootstrapScript": .bool(runtimeState.hasPendingBootstrapScript),
            "currentAssetPath": runtimeState.currentAssetPath.map { .string($0) } ?? .null,
            "diagnosticCount": .int(runtimeState.recentDiagnostics.count),
            "recentDiagnostics": .array(runtimeState.recentDiagnostics.map {
                Self.scratchpadDiagnosticJSON($0)
            }),
        ]

        if let bootstrap = runtimeState.currentBootstrap {
            result["bootstrapContractVersion"] = .int(bootstrap.contractVersion)
            result["bootstrapDocumentID"] = bootstrap.documentID.map { .string($0.uuidString) } ?? .null
            result["bootstrapDisplayName"] = .string(bootstrap.displayName)
            result["bootstrapRevision"] = bootstrap.revision.map { .int($0) } ?? .null
            result["bootstrapMissingDocument"] = .bool(bootstrap.missingDocument)
            result["bootstrapMessage"] = bootstrap.message.map { .string($0) } ?? .null
            result["bootstrapTheme"] = .string(bootstrap.theme.rawValue)
            result["bootstrapContentLength"] = bootstrap.contentHTML.map { .int($0.utf8.count) } ?? .null
            result["bootstrapContentSHA256"] = bootstrap.contentHTML.map { .string(Self.sha256Hex($0)) } ?? .null
        } else {
            result["bootstrapContractVersion"] = .null
            result["bootstrapDocumentID"] = .null
            result["bootstrapDisplayName"] = .null
            result["bootstrapRevision"] = .null
            result["bootstrapMissingDocument"] = .null
            result["bootstrapMessage"] = .null
            result["bootstrapTheme"] = .null
            result["bootstrapContentLength"] = .null
            result["bootstrapContentSHA256"] = .null
        }

        return result
    }

    func scratchpadLookupSnapshot(sessionRecord: SessionRecord) -> [String: AutomationJSONValue] {
        [
            "linked": .bool(false),
            "sessionID": .string(sessionRecord.sessionID),
            "windowID": .string(sessionRecord.windowID.uuidString),
            "workspaceID": .string(sessionRecord.workspaceID.uuidString),
            "panelID": .null, "documentID": .null, "revision": .null, "title": .null,
            "purpose": .null, "updatedAt": .null, "defaultDocumentID": .null,
            "isDefault": .bool(false), "bindingCount": .int(0),
            "sourcePanelID": .string(sessionRecord.panelID.uuidString),
            "sourceWorkspaceID": .string(sessionRecord.workspaceID.uuidString),
            "displayTitle": sessionRecord.displayTitleOverride.map { .string($0) } ?? .null,
            "repoRoot": sessionRecord.repoRoot.map { .string($0) } ?? .null,
            "cwd": sessionRecord.cwd.map { .string($0) } ?? .null,
        ]
    }

    func scratchpadLookupSnapshot(
        sessionID: String,
        target: ScratchpadPanelReference
    ) throws -> [String: AutomationJSONValue] {
        guard let scratchpad = target.webState.scratchpad,
              let link = scratchpad.sessionLink, link.sessionID == sessionID else {
            throw AutomationSocketError.invalidPayload("sessionID has no linked Scratchpad panel")
        }
        let document: ScratchpadDocument
        do {
            guard let loaded = try scratchpadDocumentStore.load(documentID: target.documentID) else {
                throw ScratchpadDocumentStoreError.missingDocument(target.documentID)
            }
            document = loaded
        } catch {
            throw AutomationSocketError.invalidPayload("could not read Scratchpad metadata: \(error.localizedDescription)")
        }
        let store = try requiredStore()
        let defaultID = store.defaultScratchpadPanel(sessionID: sessionID)?.documentID
        return [
            "linked": .bool(true), "sessionID": .string(sessionID),
            "windowID": .string(target.windowID.uuidString), "workspaceID": .string(target.workspaceID.uuidString),
            "tabID": .string(target.tabID.uuidString), "panelID": .string(target.panelID.uuidString),
            "documentID": .string(target.documentID.uuidString), "revision": .int(document.revision),
            "title": .string(document.title ?? WebPanelDefinition.scratchpad.defaultTitle),
            "purpose": document.purpose.map(AutomationJSONValue.string) ?? .null,
            "updatedAt": .string(document.updatedAt.ISO8601Format()),
            "isDefault": .bool(defaultID == target.documentID),
            "defaultDocumentID": defaultID.map { .string($0.uuidString) } ?? .null,
            "bindingCount": .int(store.linkedScratchpadPanels(sessionID: sessionID).count),
            "sourcePanelID": .string(link.sourcePanelID.uuidString),
            "sourceWorkspaceID": .string(link.sourceWorkspaceID.uuidString),
            "displayTitle": link.displayTitle.map { .string($0) } ?? .null,
            "repoRoot": link.repoRoot.map { .string($0) } ?? .null,
            "cwd": link.cwd.map { .string($0) } ?? .null,
        ]
    }

    static func scratchpadDiagnosticJSON(
        _ diagnostic: ScratchpadPanelDiagnostic
    ) -> AutomationJSONValue {
        var result: [String: AutomationJSONValue] = [
            "sequence": .int(diagnostic.sequence),
            "source": .string(diagnostic.source),
            "kind": .string(diagnostic.kind),
            "message": .string(diagnostic.message),
            "metadata": .object(
                diagnostic.metadata.reduce(into: [String: AutomationJSONValue]()) { result, entry in
                    result[entry.key] = .string(entry.value)
                }
            ),
        ]
        if let level = diagnostic.level {
            result["level"] = .string(level)
        } else {
            result["level"] = .null
        }
        return .object(result)
    }

    private func resolveAnnotationWorkspaceID(key: String, args: [String: AutomationJSONValue]) throws -> UUID {
        if key == SidebarSubspacePresentation.annotationKeyPullRequest, args.stringValue("workspaceID") == nil {
            throw AutomationSocketError.invalidPayload("workspaceID is required for a github-pr annotation")
        }
        return try resolveWorkspaceID(args: args)
    }

    /// Validates the whole request, claims or verifies the key's global color,
    /// then mutates the workspace. A live key's claim cannot be replaced; a
    /// key becomes replaceable only after its usage reaches zero across the
    /// live state and inactive persisted layout profiles.
    private func runSetWorkspaceAnnotation(
        args: [String: AutomationJSONValue]
    ) throws -> AppControlActionOutcome {
        let store = try requiredStore()
        guard let key = WorkspaceAnnotation.canonicalKey(try requireTextParameter("key", args: args)) else {
            throw AutomationSocketError.invalidPayload(
                "key must be 1-\(WorkspaceAnnotation.maximumKeyLength) ASCII letters, digits, '.', '_', or '-'"
            )
        }
        let workspaceID = try resolveAnnotationWorkspaceID(key: key, args: args)
        guard let workspace = store.state.workspacesByID[workspaceID] else {
            throw AutomationSocketError.invalidPayload("workspaceID does not exist")
        }
        let release = key == SidebarSubspacePresentation.annotationKeyPullRequest
            ? taskCoordinator?.records.record(taskSpaceWorkspaceID: workspaceID).flatMap { $0.release == nil ? nil : $0 }
            : nil
        if release != nil, callerManagedSession()?.workspaceID != workspaceID {
            throw AutomationSocketError.invalidPayload("Only a managed session in the release task space can link its preparation pull request")
        }
        guard let text = WorkspaceAnnotation.normalizedText(try requireTextParameter("text", args: args)) else {
            throw AutomationSocketError.invalidPayload(
                "text must be 1-\(WorkspaceAnnotation.maximumTextCharacterCount) characters without control, line-separator, or bidi-control characters"
            )
        }

        var url: String?
        if let rawURL = normalizedOptionalText(args.stringValue("url")) {
            guard let validatedURL = WorkspaceAnnotation.validatedURLString(rawURL) else {
                throw AutomationSocketError.invalidPayload("url must be an absolute http or https URL")
            }
            url = validatedURL
        }
        let releasePullRequest = WorkspacePullRequestLink(annotationURL: url)
        if release != nil, releasePullRequest == nil {
            throw AutomationSocketError.invalidPayload("A release preparation pull request requires a GitHub pull request URL")
        }

        var colorToken: AnnotationColorToken?
        if let rawColor = normalizedOptionalText(args.stringValue("color")) {
            guard let parsedToken = AnnotationColorToken.parse(rawColor) else {
                let namedTokens = AnnotationColorToken.NamedColor.allCases.map(\.rawValue).joined(separator: ", ")
                throw AutomationSocketError.invalidPayload(
                    "color must be one of \(namedTokens), or #RRGGBB"
                )
            }
            colorToken = parsedToken
        }

        var primary: Bool?
        switch args["primary"] {
        case nil, .null?:
            break
        default:
            guard let parsedPrimary = args.boolValue("primary") else {
                throw AutomationSocketError.invalidPayload("primary must be true or false")
            }
            primary = parsedPrimary
        }

        let annotation = WorkspaceAnnotation(text: text, url: url)
        let isExistingKey = workspace.annotations[key] != nil
        if isExistingKey == false,
           workspace.annotations.count >= WorkspaceAnnotation.maximumAnnotationsPerWorkspace {
            throw AutomationSocketError.invalidPayload(
                "workspace already has \(WorkspaceAnnotation.maximumAnnotationsPerWorkspace) annotations; clear one first or update an existing key"
            )
        }

        guard let annotationStyleStore else {
            throw AutomationSocketError.invalidPayload("annotation styles are unavailable in this app instance")
        }

        let existingToken = annotationStyleStore.colorTokensByKey[key]
        let resolvedToken: AnnotationColorToken
        if let existingToken {
            if let colorToken,
               colorToken.isVisuallyEquivalent(to: existingToken) == false {
                let liveUsageCount = liveAnnotationUsageCount(forKey: key, in: store.state)
                guard liveUsageCount == 0 else {
                    throw AutomationSocketError.annotationColorLocked(
                        key: key,
                        currentColor: existingToken.storageValue
                    )
                }
                let inactiveUsageCount: Int
                do {
                    inactiveUsageCount = try inactiveAnnotationUsageCountsProvider()[key, default: 0]
                } catch {
                    throw AutomationSocketError.annotationUsageUnavailable
                }
                guard inactiveUsageCount == 0 else {
                    throw AutomationSocketError.annotationColorLocked(
                        key: key,
                        currentColor: existingToken.storageValue
                    )
                }
                resolvedToken = colorToken
            } else {
                resolvedToken = existingToken
            }
        } else if let colorToken {
            // A missing claim can follow a legacy upgrade or failed startup
            // migration. Adopt the first explicit color instead of rejecting
            // against a fabricated, unpersisted automatic token.
            resolvedToken = colorToken
        } else {
            do {
                resolvedToken = try AnnotationStyleStore.automaticColorToken(
                    forKey: key,
                    avoiding: Set(annotationStyleStore.colorTokensByKey.values.map(\.baseHexValue))
                )
            } catch {
                throw AutomationSocketError.invalidPayload(
                    "failed to allocate annotation color: \(error.localizedDescription)"
                )
            }
        }

        // Persist before the reducer mutation so every successful first use
        // has a durable claim and a failed style write cannot create an
        // annotation whose color may change on restart.
        let didChangeStyle: Bool
        do {
            if let existingToken,
               existingToken.isVisuallyEquivalent(to: resolvedToken) {
                didChangeStyle = false
            } else {
                didChangeStyle = try annotationStyleStore.setColor(resolvedToken, forKey: key)
            }
        } catch {
            throw AutomationSocketError.invalidPayload(
                "failed to persist annotation style: \(error.localizedDescription)"
            )
        }

        let didConfirmReleasePullRequest: Bool
        if let release, let taskCoordinator {
            didConfirmReleasePullRequest = try taskCoordinator.setReleasePreparationPullRequest(releasePullRequest, for: release)
        } else {
            didConfirmReleasePullRequest = false
        }
        let didChangeAnnotation = store.send(
            .setWorkspaceAnnotation(workspaceID: workspaceID, key: key, annotation: annotation, primary: primary)
        )
        return .init(
            didMutateState: didChangeStyle || didChangeAnnotation || didConfirmReleasePullRequest,
            result: [
                "workspaceID": .string(workspaceID.uuidString),
                "key": .string(key),
            ]
        )
    }

    private func liveAnnotationUsageCount(forKey key: String, in state: AppState) -> Int {
        state.workspacesByID.values.reduce(into: 0) { count, workspace in
            if workspace.annotations[key] != nil {
                count += 1
            }
        }
    }

    func annotationKeysSnapshot() throws -> [String: AutomationJSONValue] {
        guard let annotationStyleStore else {
            throw AutomationSocketError.invalidPayload("annotation styles are unavailable in this app instance")
        }
        return [
            "keys": .array(
                annotationStyleStore.registeredKeys()
                    .map(AutomationJSONValue.string)
            ),
        ]
    }

    /// Upper bound on returned terminal text, applied from the end so the most
    /// recent output survives.
    static let terminalVisibleTextByteLimit = 256 * 1024

    func terminalVisibleTextResult(args: [String: AutomationJSONValue]) throws -> [String: AutomationJSONValue] {
        let resolved = try resolveTerminalTarget(payload: args)
        let store = try requiredStore()
        guard let workspace = store.state.workspacesByID[resolved.workspaceID],
              case .terminal(let terminalState) = workspace.panelState(for: resolved.panelID) else {
            throw AutomationSocketError.invalidPayload("panelID is not a terminal panel")
        }

        let callerSessionID = requestContext().callerSessionID
        let ownSessionID = sessionRuntimeStore.sessionRegistry.activeSession(for: resolved.panelID)?.sessionID
        let isForeignRead = callerSessionID == nil || callerSessionID != ownSessionID
        if isForeignRead, terminalState.allowsAgentReads == false {
            ToasttyLog.info(
                "Denied terminal read on a private panel",
                category: .automation,
                metadata: [
                    "caller_session_id": callerSessionID ?? "none",
                    "panel_id": resolved.panelID.uuidString,
                ]
            )
            throw AutomationSocketError.panelReadDenied(panelID: resolved.panelID)
        }

        let includeScrollback: Bool
        if args["includeScrollback"] == nil {
            includeScrollback = false
        } else if let value = args.boolValue("includeScrollback") {
            includeScrollback = value
        } else {
            throw AutomationSocketError.invalidPayload("includeScrollback must be a boolean")
        }

        let tail: Int?
        if args["tail"] == nil {
            tail = nil
        } else if let value = args.intValue("tail"), value >= 1 {
            tail = value
        } else {
            throw AutomationSocketError.invalidPayload("tail must be an integer greater than or equal to 1")
        }

        guard let fullText = terminalRuntimeRegistry.readVisibleText(
            panelID: resolved.panelID,
            includeScrollback: includeScrollback
        ) else {
            throw AutomationSocketError.invalidPayload("terminal visible text unavailable for panelID \(resolved.panelID.uuidString)")
        }

        let bounded = Self.boundedTerminalText(fullText, tail: tail, byteLimit: Self.terminalVisibleTextByteLimit)

        if isForeignRead {
            let callerRecord = callerSessionID.flatMap {
                sessionRuntimeStore.sessionRegistry.activeSession(sessionID: $0)
            }
            terminalRuntimeRegistry.terminalReadActivityStore.recordRead(
                panelID: resolved.panelID,
                sessionID: callerRecord?.sessionID,
                label: callerRecord.map { $0.displayTitleOverride ?? $0.agent.displayName }
            )
        }

        var result: [String: AutomationJSONValue] = [
            "workspaceID": .string(resolved.workspaceID.uuidString),
            "panelID": .string(resolved.panelID.uuidString),
            "text": .string(bounded.text),
            "lineCount": .int(bounded.lineCount),
            "truncated": .bool(bounded.truncated),
            "includesScrollback": .bool(includeScrollback),
        ]
        if let needle = normalizedOptionalText(args.stringValue("contains")) {
            result["contains"] = .bool(bounded.text.contains(needle))
        }
        return result
    }

    /// Lists workspaces in window order. Scoped callers see only the workspaces
    /// they may automate, so the list never reveals one they could not target.
    func workspaceListSnapshot(windowID: UUID?) throws -> [String: AutomationJSONValue] {
        let store = try requiredStore()
        let windows: [WindowState]
        if let windowID {
            guard let window = store.state.windows.first(where: { $0.id == windowID }) else {
                throw AutomationSocketError.invalidPayload("windowID does not exist")
            }
            windows = [window]
        } else {
            windows = store.state.windows
        }

        let callerSessionID = requestContext().callerSessionID
        var entries: [AutomationJSONValue] = []
        for window in windows {
            for (offset, workspaceID) in window.workspaceIDs.enumerated() {
                guard let workspace = store.state.workspacesByID[workspaceID],
                      sessionRuntimeStore.allowsWorkspaceAutomation(
                          callerSessionID: callerSessionID,
                          of: workspaceID
                      ) else {
                    continue
                }
                var terminalCwds = Set<String>()
                var activeSessions: [AutomationJSONValue] = []
                var busyTerminalCount = 0
                // Sorted panel order keeps the session listing deterministic.
                for (panelID, panel) in workspace.allPanelsByID.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                    guard case .terminal(let terminalState) = panel else { continue }
                    if terminalState.cwd.isEmpty == false {
                        terminalCwds.insert(terminalState.cwd)
                    }
                    if terminalRuntimeRegistry.promptState(panelID: panelID) == .busy {
                        busyTerminalCount += 1
                    }
                    if let session = sessionRuntimeStore.sessionRegistry.activeSession(for: panelID) {
                        activeSessions.append(.object([
                            "sessionID": .string(session.sessionID),
                            "agent": .string(session.agent.rawValue),
                            "panelID": .string(panelID.uuidString),
                        ]))
                    }
                }
                // Same counts the close-workspace confirmation uses; workspace.close
                // itself does not ask, so callers check these first.
                let documents = webPanelRuntimeRegistry.localDocumentCloseConfirmationSummary(
                    panelIDs: workspace.allPanelsByID.keys
                )
                let releaseMergeURL: String? = sessionRuntimeStore.workspaceMergeCoordinator?.request(workspaceID: workspaceID).flatMap { request in
                    guard request.releasePreparation == true, sessionRuntimeStore.workspaceAllowsPullRequestActions(workspace),
                          TaskBoard.pullRequestLink(workspace) == request.pullRequest else { return nil }
                    return request.pullRequest.url
                }
                entries.append(.object([
                    "windowID": .string(window.id.uuidString),
                    "workspaceID": .string(workspaceID.uuidString),
                    "index": .int(offset + 1),
                    "title": .string(workspace.title),
                    "isSelected": .bool(store.state.selectedWorkspaceID(in: window.id) == workspaceID),
                    "annotations": .array(annotationsJSON(for: workspace)),
                    "done": .bool(workspace.doneAt != nil),
                    "releaseMergePullRequestURL": releaseMergeURL.map(AutomationJSONValue.string) ?? .null,
                    "terminalCwds": .array(terminalCwds.sorted().map(AutomationJSONValue.string)),
                    "activeSessions": .array(activeSessions),
                    "busyTerminalCount": .int(busyTerminalCount),
                    "unsavedDocumentCount": .int(documents.dirtyDraftCount + documents.saveInProgressCount),
                ]))
            }
        }
        // A scoped caller's list omits workspaces outside its scope, so it cannot
        // prove that no workspace uses a given directory.
        let callerIsScoped = callerSessionID.map { sessionRuntimeStore.isWorkspaceScoped(sessionID: $0) } ?? false
        return ["workspaces": .array(entries), "callerIsScoped": .bool(callerIsScoped)]
    }

    func workspaceSnapshot(workspaceID: UUID) throws -> [String: AutomationJSONValue] {
        let store = try requiredStore()
        guard let workspace = store.state.workspacesByID[workspaceID] else {
            throw AutomationSocketError.invalidPayload("workspaceID does not exist")
        }

        let slotInfos = workspace.layoutTree.allSlotInfos
        let tabIDs = workspace.tabIDs.map { AutomationJSONValue.string($0.uuidString) }
        let slotIDs = slotInfos.map { AutomationJSONValue.string($0.slotID.uuidString) }
        let slotPanelIDs = slotInfos.map { AutomationJSONValue.string($0.panelID.uuidString) }
        let shortcutNumbersByPanelID = workspace.terminalShortcutNumbersByPanelID(
            limit: DisplayShortcutConfig.maxPanelFocusShortcutCount
        )
        let slotMappings = slotInfos.map { slotInfo -> AutomationJSONValue in
            var entry: [String: AutomationJSONValue] = [
                "slotID": .string(slotInfo.slotID.uuidString),
                "panelID": .string(slotInfo.panelID.uuidString),
            ]
            switch workspace.panels[slotInfo.panelID] {
            case .terminal(let terminalState):
                let promptState = terminalRuntimeRegistry.promptState(panelID: slotInfo.panelID)
                let session = sessionRuntimeStore.sessionRegistry.activeSession(for: slotInfo.panelID)
                entry["panelKind"] = .string("terminal")
                entry["title"] = .string(currentTerminalTitle(panelID: slotInfo.panelID, terminalState: terminalState))
                entry["cwd"] = .string(terminalState.cwd)
                entry["shell"] = .string(terminalState.shell)
                entry["profileID"] = terminalState.profileBinding.map { .string($0.profileID) } ?? .null
                entry["shortcutNumber"] = shortcutNumbersByPanelID[slotInfo.panelID].map { .int($0) } ?? .null
                entry["promptState"] = .string(Self.promptStateLabel(promptState))
                entry["isBusy"] = .bool(promptState == .busy)
                entry["sessionID"] = session.map { .string($0.sessionID) } ?? .null
                entry["agent"] = session.map { .string($0.agent.rawValue) } ?? .null
                entry["readable"] = .bool(terminalState.allowsAgentReads)
            case .web(let webState):
                entry["panelKind"] = .string("web")
                entry["webDefinition"] = .string(webState.definition.rawValue)
                entry["title"] = .string(webState.title)
            case nil:
                break
            }
            return .object(entry)
        }
        let selectedTabID = workspace.resolvedSelectedTabID
        let selectedTabIndex: Int? = selectedTabID.flatMap { tabID in
            workspace.tabIDs.firstIndex(of: tabID).map { $0 + 1 }
        }
        let rightPanelTabIDs = workspace.rightAuxPanel.tabIDs.map { AutomationJSONValue.string($0.uuidString) }
        let rightPanelPanelIDs = workspace.rightAuxPanel.orderedTabs.map { AutomationJSONValue.string($0.panelID.uuidString) }
        let rightPanelTabs = workspace.rightAuxPanel.orderedTabs.map { tab -> AutomationJSONValue in
            let panelKind: String
            let webDefinition: AutomationJSONValue
            let panelTitle: String
            var filePath: AutomationJSONValue = .null
            var url: AutomationJSONValue = .null
            var scratchpadDocumentID: AutomationJSONValue = .null
            var scratchpadRevision: AutomationJSONValue = .null
            var scratchpadSessionID: AutomationJSONValue = .null
            switch tab.panelState {
            case .terminal(let terminalState):
                panelKind = "terminal"
                webDefinition = .null
                panelTitle = currentTerminalTitle(panelID: tab.panelID, terminalState: terminalState)
            case .web(let webState):
                panelKind = "web"
                webDefinition = .string(webState.definition.rawValue)
                panelTitle = webState.title
                if webState.definition == .localDocument {
                    filePath = webState.localDocument?.filePath.map(AutomationJSONValue.string) ?? .null
                } else if webState.definition == .browser {
                    url = webState.restorableURL.map(AutomationJSONValue.string) ?? .null
                } else if webState.definition == .scratchpad, let scratchpad = webState.scratchpad {
                    scratchpadDocumentID = .string(scratchpad.documentID.uuidString)
                    scratchpadRevision = .int(scratchpad.revision)
                    scratchpadSessionID = scratchpad.sessionLink
                        .map { .string($0.sessionID) } ?? .null
                }
            }
            return .object([
                "tabID": .string(tab.id.uuidString),
                "panelID": .string(tab.panelID.uuidString),
                "panelKind": .string(panelKind),
                "webDefinition": webDefinition,
                "title": .string(panelTitle),
                "filePath": filePath,
                "url": url,
                "scratchpadDocumentID": scratchpadDocumentID,
                "scratchpadRevision": scratchpadRevision,
                "scratchpadSessionID": scratchpadSessionID,
            ])
        }
        let rightPanel: AutomationJSONValue = .object([
            "isVisible": .bool(workspace.rightAuxPanel.isVisible),
            "width": .double(workspace.rightAuxPanel.width),
            "hasCustomWidth": .bool(workspace.rightAuxPanel.hasCustomWidth),
            "isMaximized": .bool(workspace.rightAuxPanelMaximized),
            "tabCount": .int(workspace.rightAuxPanel.tabIDs.count),
            "activeTabID": workspace.rightAuxPanel.activeTabID.map { .string($0.uuidString) } ?? .null,
            "activePanelID": workspace.rightAuxPanel.activePanelID.map { .string($0.uuidString) } ?? .null,
            "focusedPanelID": workspace.rightAuxPanel.focusedPanelID.map { .string($0.uuidString) } ?? .null,
            "tabIDs": .array(rightPanelTabIDs),
            "panelIDs": .array(rightPanelPanelIDs),
            "tabs": .array(rightPanelTabs),
        ])
        let rootSplitRatio: AutomationJSONValue
        switch workspace.layoutTree {
        case .split(_, _, let ratio, _, _):
            rootSplitRatio = .double(ratio)
        case .slot:
            rootSplitRatio = .null
        }
        return [
            "workspaceID": .string(workspaceID.uuidString),
            "annotations": .array(annotationsJSON(for: workspace)),
            "done": .bool(workspace.doneAt != nil),
            // Placement metadata does not grant automation access to the parent.
            "parentWorkspaceID": workspace.parentWorkspaceID
                .map { .string($0.uuidString) } ?? .null,
            "spawningSessionID": workspace.spawningSessionID.map(AutomationJSONValue.string) ?? .null,
            "subspaceWorkspaceIDs": .array(
                store.state.subspaceWorkspaceIDs(of: workspaceID)
                    .filter { callerMayAutomate($0) }
                    .map { .string($0.uuidString) }
            ),
            "tabCount": .int(workspace.tabIDs.count),
            "selectedTabID": selectedTabID.map { .string($0.uuidString) } ?? .null,
            "selectedTabIndex": selectedTabIndex.map { .int($0) } ?? .null,
            "tabIDs": .array(tabIDs),
            "slotCount": .int(slotInfos.count),
            "layoutPanelCount": .int(workspace.panels.count),
            "panelCount": .int(workspace.allPanelsByID.count),
            "focusedPanelID": workspace.focusedPanelID.map { .string($0.uuidString) } ?? .null,
            "rightPanel": rightPanel,
            "rootSplitRatio": rootSplitRatio,
            "slotIDs": .array(slotIDs),
            "slotPanelIDs": .array(slotPanelIDs),
            "slotMappings": .array(slotMappings),
            "layoutSignature": .string(layoutSignature(for: workspace)),
        ]
    }

    func layoutSignature(for workspace: WorkspaceState) -> String {
        let slotSignature = workspace.layoutTree.allSlotInfos
            .map { "\($0.slotID.uuidString):\($0.panelID.uuidString)" }
            .joined(separator: ",")
        let focusSignature = workspace.focusedPanelID?.uuidString ?? "nil"
        let rootSignature: String
        switch workspace.layoutTree {
        case .split(_, _, let ratio, _, _):
            rootSignature = String(format: "%.6f", ratio)
        case .slot:
            rootSignature = "slot"
        }
        return "focus=\(focusSignature);root=\(rootSignature);slots=\(slotSignature)"
    }

    func normalizedOptionalText(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Bytewise key order keeps the annotation listing deterministic; the
    /// reported color is the effective explicit-or-fallback token.
    func annotationsJSON(for workspace: WorkspaceState) -> [AutomationJSONValue] {
        workspace.annotations
            .sorted { $0.key < $1.key }
            .map { key, annotation -> AutomationJSONValue in
                let colorToken = annotationStyleStore?.effectiveColorToken(forKey: key)
                    ?? AnnotationStyleStore.fallbackColorToken(forKey: key)
                return .object([
                    "key": .string(key),
                    "text": .string(annotation.text),
                    "url": annotation.url.map(AutomationJSONValue.string) ?? .null,
                    "color": .string(colorToken.storageValue),
                    "primary": .bool(key == workspace.primaryAnnotationKey),
                ])
            }
    }

    static func sha256Hex(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func promptStateLabel(_ state: TerminalPromptState) -> String {
        switch state {
        case .unavailable:
            return "unavailable"
        case .exited:
            return "exited"
        case .idleAtPrompt:
            return "idleAtPrompt"
        case .busy:
            return "busy"
        }
    }

    func currentTerminalTitle(panelID: UUID, terminalState: TerminalPanelState) -> String {
        terminalRuntimeRegistry.terminalLiveTitleStore.title(for: panelID) ?? terminalState.title
    }

    func locatePanel(_ panelID: UUID) -> (windowID: UUID, workspaceID: UUID)? {
        guard let store else {
            return nil
        }
        guard let selection = store.state.workspaceSelection(containingPanelID: panelID) else {
            return nil
        }
        return (selection.windowID, selection.workspaceID)
    }
}

private extension Dictionary where Key == String, Value == AutomationJSONValue {
    func stringValue(_ key: String) -> String? {
        switch self[key] {
        case .string(let value):
            return value
        case .int(let value):
            return String(value)
        case .double(let value):
            return String(value)
        case .bool(let value):
            return value ? "true" : "false"
        default:
            return nil
        }
    }

    func intValue(_ key: String) -> Int? {
        switch self[key] {
        case .int(let value):
            return value
        case .string(let value):
            return Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    func boolValue(_ key: String) -> Bool? {
        switch self[key] {
        case .bool(let value):
            return value
        case .string(let value):
            switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes":
                return true
            case "false", "0", "no":
                return false
            default:
                return nil
            }
        default:
            return nil
        }
    }

    func uuid(_ key: String) -> UUID? {
        guard let value = stringValue(key) else {
            return nil
        }
        return UUID(uuidString: value)
    }

    func stringArrayValue(_ key: String) -> [String] {
        switch self[key] {
        case .string(let value):
            return [value]
        case .array(let values):
            return values.compactMap {
                switch $0 {
                case .string(let value):
                    return value
                case .int(let value):
                    return String(value)
                case .double(let value):
                    return String(value)
                case .bool(let value):
                    return value ? "true" : "false"
                default:
                    return nil
                }
            }
        default:
            return []
        }
    }
}

extension AppControlExecutor {
    /// Applies `tail` (last N lines) and then a byte cap from the end. Lines
    /// are split on newlines only; content is not trimmed or sanitized.
    static func boundedTerminalText(
        _ text: String,
        tail: Int?,
        byteLimit: Int
    ) -> (text: String, lineCount: Int, truncated: Bool) {
        var truncated = false
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // A trailing newline yields an empty final element; it is not a line.
        if lines.last == "" {
            lines.removeLast()
        }
        if let tail, lines.count > tail {
            lines = Array(lines.suffix(tail))
            truncated = true
        }
        // Untouched text keeps its original bytes (including any trailing
        // newline) so existing callers see exactly what they did before.
        var joined = truncated ? lines.joined(separator: "\n") : text
        if joined.utf8.count > byteLimit {
            truncated = true
            var utf8 = Array(joined.utf8.suffix(byteLimit))
            // Drop a partial leading scalar so the result stays valid UTF-8.
            while let first = utf8.first, first & 0xC0 == 0x80 {
                utf8.removeFirst()
            }
            joined = String(decoding: utf8, as: UTF8.self)
            lines = joined.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        }
        return (joined, lines.count, truncated)
    }
}

#if os(Linux)
/// `toastty browser` (Linux only; `LinuxBrowserAutomation`) resolves and
/// reports browser panels the way `panel.browser.state` does.
extension AppControlExecutor {
    func linuxBrowserTarget(
        args: [String: AutomationJSONValue],
        context: AutomationRequestContext
    ) throws -> (workspaceID: UUID, panelID: UUID, webState: WebPanelState) {
        try withRequestContext(context) { try resolveBrowserTarget(payload: args) }
    }

    func linuxBrowserTargetIfPresent(
        args: [String: AutomationJSONValue],
        context: AutomationRequestContext
    ) throws -> (workspaceID: UUID, panelID: UUID, webState: WebPanelState)? {
        try withRequestContext(context) { try resolveBrowserTargetIfPresent(payload: args) }
    }

    func linuxBrowserWorkspaceID(args: [String: AutomationJSONValue], context: AutomationRequestContext) throws -> UUID {
        try withRequestContext(context) {
            guard let rawPanelID = args.stringValue("panelID") else {
                return try resolveWorkspaceID(args: args)
            }
            guard let panelID = UUID(uuidString: rawPanelID) else {
                throw AutomationSocketError.invalidPayload("panelID must be a UUID")
            }
            guard let location = locatePanel(panelID) else {
                throw AutomationSocketError.invalidPayload("panelID does not exist")
            }
            try enforceWorkspaceAutomationAccess(location.workspaceID)
            return location.workspaceID
        }
    }

    func linuxBrowserAccessibleWorkspaceIDs(_ ids: [UUID], context: AutomationRequestContext) -> [UUID] {
        withRequestContext(context) { ids.filter { callerMayAutomateWorkspace($0) } }
    }

    func linuxBrowserPlacement(_ rawValue: String) throws -> WebPanelPlacement {
        try webPanelPlacement(args: ["placement": .string(rawValue)])
    }

    func linuxBrowserStateSnapshot(
        workspaceID: UUID,
        panelID: UUID,
        webState: WebPanelState,
        runtimeState: BrowserPanelRuntimeAutomationState
    ) -> [String: AutomationJSONValue] {
        browserPanelStateSnapshot(workspaceID: workspaceID, panelID: panelID, webState: webState, runtimeState: runtimeState)
    }
}
#endif

#if os(Linux)
/// Internal doors to this file's private helpers, for the Linux-only
/// workspace page commands (linux/Sources/ToasttyAppLogic/WorkspaceOverview).
extension AppControlExecutor {
    func workspaceIDDefaultingToCallerSession(_ args: [String: AutomationJSONValue]) throws -> UUID {
        try resolveWorkspaceIDDefaultingToCallerSession(args: args)
    }

    func scratchpadDocumentIDArgument(_ args: [String: AutomationJSONValue], required: Bool) throws -> UUID? {
        try scratchpadDocumentID(args: args, required: required)
    }

    func scratchpadSessionIDArgument(_ args: [String: AutomationJSONValue]) throws -> String {
        try scratchpadSessionID(args: args)
    }

    func boundScratchpad(sessionID: String, documentID: UUID?) throws -> ScratchpadPanelReference? {
        try sessionScratchpadTarget(sessionID: sessionID, documentID: documentID)
    }
}
#endif
