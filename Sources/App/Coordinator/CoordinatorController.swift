import AppKit
import Combine
import CoreState
import Foundation
import RemoteProtocol

/// The part of the agent launcher the coordinator uses. A protocol so tests
/// can start the coordinator without terminals.
@MainActor
protocol CoordinatorAgentLaunching: AnyObject {
    /// Launches into the given terminal without moving focus and with no
    /// first message. A Codex agent reads all of the coordinator's
    /// instructions (`CoordinatorFolder.codexProjectDocMaxBytes`) and gets
    /// the policy in `cwd` as its developer instructions
    /// (`CoordinatorFolder.codexDeveloperInstructions()`). With `resume`,
    /// the agent goes on with that conversation, as a relaunch resumes it.
    func launchCoordinator(
        profileID: String,
        workspaceID: UUID,
        panelID: UUID,
        cwd: String,
        environment: [String: String],
        model: String?,
        reasoningEffort: String?,
        resume: ManagedAgentResumeRecord?,
        settleFirstPromptAfterResume: Bool
    ) async throws -> AgentLaunchResult

    /// What the profile would run, resolved as a launch resolves it,
    /// without launching anything. Throws when no profile has the ID.
    func profileExecutableState(profileID: String) throws -> AgentProfileExecutableState

    /// The argv of a Codex profile whose arguments cannot take the raised
    /// `project_doc_max_bytes` that the coordinator's start and resume
    /// add. `nil` when they can, or when the profile is not Codex's.
    func codexArgvLackingProjectDocMaxBytes(profileID: String) -> [String]?

    /// Plans the launch that `launchCoordinator` types, and types nothing:
    /// the coordinator runs the planned command as a process of Toastty's
    /// own (`AgentDirectSession`). The session exists when this returns.
    func planCoordinatorLaunch(
        profileID: String,
        workspaceID: UUID,
        panelID: UUID,
        cwd: String,
        environment: [String: String],
        model: String?,
        reasoningEffort: String?,
        resumeNativeSessionID: String?,
        scopedWorkspaceIDs: Set<UUID>?
    ) async throws -> ManagedAgentLaunchPlan

    /// Types the sign-in command of the profile's agent, Claude Code or
    /// Codex, into the given terminal's shell. It starts no agent session.
    func typeSignInCommand(profileID: String, panelID: UUID) throws
}

extension CoordinatorAgentLaunching {
    func typeSignInCommand(profileID: String, panelID: UUID) throws {
        throw CoordinatorError("This launcher cannot type a sign-in command.")
    }

    func planCoordinatorLaunch(
        profileID: String,
        workspaceID: UUID,
        panelID: UUID,
        cwd: String,
        environment: [String: String],
        model: String?,
        reasoningEffort: String?,
        resumeNativeSessionID: String?,
        scopedWorkspaceIDs: Set<UUID>?
    ) async throws -> ManagedAgentLaunchPlan {
        throw CoordinatorError("This launcher cannot plan a launch without a terminal.")
    }
}

extension AgentLaunchService: CoordinatorAgentLaunching {
    func typeSignInCommand(profileID: String, panelID: UUID) throws {
        try typeAgentSignInCommand(profileID: profileID, panelID: panelID)
    }

    func planCoordinatorLaunch(
        profileID: String,
        workspaceID: UUID,
        panelID: UUID,
        cwd: String,
        environment: [String: String],
        model: String?,
        reasoningEffort: String?,
        resumeNativeSessionID: String?,
        scopedWorkspaceIDs: Set<UUID>?
    ) async throws -> ManagedAgentLaunchPlan {
        try await planLaunchWithoutTerminal(
            profileID: profileID,
            workspaceID: workspaceID,
            panelID: panelID,
            cwd: cwd,
            environment: environment,
            model: model,
            reasoningEffort: reasoningEffort,
            resumeNativeSessionID: resumeNativeSessionID,
            scopedWorkspaceIDs: scopedWorkspaceIDs,
            codexProjectDocMaxBytes: CoordinatorFolder.codexProjectDocMaxBytes,
            isCoordinator: true
        )
    }

    func launchCoordinator(
        profileID: String,
        workspaceID: UUID,
        panelID: UUID,
        cwd: String,
        environment: [String: String],
        model: String?,
        reasoningEffort: String?,
        resume: ManagedAgentResumeRecord?,
        settleFirstPromptAfterResume: Bool = false
    ) async throws -> AgentLaunchResult {
        try await launchAsync(
            profileID: profileID,
            workspaceID: workspaceID,
            panelID: panelID,
            cwd: cwd,
            environment: environment,
            model: model,
            reasoningEffort: reasoningEffort,
            focusPolicy: .preserveFirstResponder,
            codexProjectDocMaxBytes: CoordinatorFolder.codexProjectDocMaxBytes,
            // Read for Codex only: another agent does not use the text.
            codexDeveloperInstructions: profileID == AgentKind.codex.rawValue
                ? CoordinatorFolder(directoryURL: URL(fileURLWithPath: cwd, isDirectory: true)).codexDeveloperInstructions()
                : nil,
            isCoordinator: true,
            resume: resume,
            settleFirstPromptAfterResume: settleFirstPromptAfterResume
        )
    }
}

struct CoordinatorError: LocalizedError, Equatable {
    let message: String
    /// An installed agent that can start the coordinator in place of a
    /// configured one that is not installed.
    let alternativeAgent: CoordinatorAgentChoice?
    /// The agent that has no plan sign-in: its sign-in is the fix.
    let signInAgent: AgentKind?

    init(_ message: String, alternativeAgent: CoordinatorAgentChoice? = nil, signInAgent: AgentKind? = nil) {
        self.message = message
        self.alternativeAgent = alternativeAgent
        self.signInAgent = signInAgent
    }

    var errorDescription: String? { message }
}

/// An installed agent profile that a person can choose to start the
/// coordinator with, in place of the configured one.
struct CoordinatorAgentChoice: Equatable {
    var profileID: String
    var displayName: String
    /// The configured profile that is not installed.
    var configuredProfileID: String
}

/// Owns the coordinator: one long-lived agent session in its own pinned
/// workspace. This is the one place that knows which workspace and session
/// that is, and `send` is the one way to give it text.
///
/// The coordinator is not a task. It has no task record, so it is in no task
/// list, stage or webhook event. Its state is the task records and the files
/// in its folder, so a fresh session can always replace it.
@MainActor
final class CoordinatorController: ObservableObject {
    enum AgentState: String, Equatable {
        /// No agent session runs in the coordinator's terminal.
        case notRunning
        /// Toastty is starting the agent.
        case starting
        case running
    }

    /// What the coordinator is right now.
    struct Status: Equatable {
        var location: CoordinatorLocation
        var agentState: AgentState
        /// The agent session in the coordinator's terminal, while one runs.
        var session: SessionRecord?
        /// Why the last start did not work, until the next start.
        var startFailure: String?
        /// The start did not work, or the agent ended, because the agent
        /// has no plan sign-in. `signIn` is the fix.
        var startFailureNeedsSignIn = false
        /// The sign-in command runs in the coordinator's terminal, and the
        /// agent starts again when it ends; see `signIn`.
        var awaitsSignIn = false
        var queuedCount: Int
        /// Why the first queued entry waits.
        var hold: CoordinatorSendHold?
        /// The agent is a process of Toastty's own (`AgentDirectSession`),
        /// or starts as one. Its terminal is a plain shell: nothing of the
        /// agent's waits there.
        var agentIsDirectSession = false
    }

    struct StartResult: Equatable {
        var location: CoordinatorLocation
        /// The workspace was created by this call.
        var createdWorkspace: Bool
        /// This call started the agent. False when one already ran.
        var startedAgent: Bool
        var sessionID: String?
    }

    enum SendResult: Equatable {
        /// Typed and submitted at the agent's open prompt.
        case sent
        /// Typed, but the terminal did not confirm the Return key. It is
        /// not typed again.
        case sentUnconfirmed
        /// Kept until the agent's prompt is open. `position` counts from 1.
        case queued(position: Int, hold: CoordinatorSendHold)
        /// Not typed and not kept: the caller asked for no queue, and still
        /// has the text.
        case held(CoordinatorSendHold)
        /// Typed into the agent's running turn: the user's message steered
        /// it. Only `sendUserText` and `steerQueuedEntry` steer.
        case steered
        /// Typed into the running turn, but the terminal did not confirm
        /// the Return key. It is not typed again.
        case steeredUnconfirmed

        /// The text went into the terminal.
        var wasTyped: Bool {
            switch self {
            case .sent, .sentUnconfirmed, .steered, .steeredUnconfirmed: true
            case .queued, .held: false
            }
        }
    }

    /// The most entries that wait for an open prompt. An agent restart
    /// keeps them all. An app quit keeps the user's own messages, which
    /// are saved in `queueFileURL`, and loses the others: a sender such as
    /// the wake digests keeps its own copy until `send` returns.
    static let maximumQueuedEntries = 50

    /// The coordinator's workspace whose agent Toastty is starting. A start
    /// belongs to its workspace: a coordinator opened after that one closed
    /// gets its own start.
    @Published private var startingWorkspaceID: UUID?
    /// The start that runs makes a direct session. It is known before the
    /// session exists, so that the status never shows such a start as an
    /// agent's in the terminal.
    @Published private var startsDirectSession = false
    /// The start under way goes on with the conversation of an agent that
    /// ended by itself: the chat keeps that conversation's rows meanwhile.
    @Published private var startsResume = false
    @Published private var failedStart: FailedStart?
    /// The agent session that runs in the coordinator's terminal, when it
    /// is no direct session, with its conversation as the terminal saved it
    /// to resume: read while the agent runs, because the terminal drops it
    /// when the agent ends.
    private var terminalAgent: (sessionID: String, conversation: ManagedAgentResumeRecord?)?
    /// The conversation of the terminal agent that ended by itself, which
    /// `open` goes on with. Until the next start, or until the coordinator
    /// moves to another workspace or terminal.
    private var endedTerminalConversation: (location: CoordinatorLocation, record: ManagedAgentResumeRecord)?
    /// For one session of the coordinator, checked as it starts or
    /// resumes: the argv of its Codex profile when that argv could not take
    /// the raised `project_doc_max_bytes`.
    @Published private var instructionsLimitCheck: (sessionID: String, argvLackingLimit: [String]?)?
    /// The profile argv whose notice the user chose not to see again: the
    /// limit may be set in the helper it runs or in Codex's config.
    @Published private var instructionsNoticeHiddenArgv: [String]?
    private let defaults: UserDefaults?
    static let instructionsNoticeHiddenArgvKey = "toastty.coordinator.instructionsNoticeHiddenArgv"
    /// The agent session that Toastty last started for the coordinator in
    /// this run. Its conversation is new, unlike one that a relaunch
    /// resumes.
    @Published private(set) var startedSessionID: String?
    @Published private(set) var queuedCount = 0
    @Published private(set) var hold: CoordinatorSendHold?
    /// The turn whose host refused a steer, for example because the
    /// terminal did not take the text. Messages wait for the rest of it.
    @Published private var turnThatRefusedASteer: RemoteInputEpoch?

    let store: AppStore
    let sessionRuntimeStore: SessionRuntimeStore
    private weak var launcher: (any CoordinatorAgentLaunching)?
    private let folder: CoordinatorFolder
    /// The files the user attached to messages for the coordinator.
    let attachments: CoordinatorAttachments
    /// Where the user's waiting messages are saved, or `nil` to save none.
    private let queueFileURL: URL?
    /// Where the coordinator's workspace and terminal are saved, or `nil`
    /// to save nothing; see `CoordinatorWorkspaceRecord`.
    private let workspaceFileURL: URL?
    /// What the file at `workspaceFileURL` holds.
    private var savedWorkspaceRecord: CoordinatorWorkspaceRecord?
    private let configLoader: () throws -> TasksConfig
    /// Tells the agent of the given profile that the coordinator's folder
    /// is trusted, before that agent starts there. See `ClaudeFolderTrust`.
    private let trustFolder: @MainActor (_ profileID: String, _ directory: String) async -> Void
    private let deliverText: (String, UUID) -> TerminalInputDeliveryResult
    private let promptState: (UUID) -> TerminalPromptState
    private let managedAgentRestoreState: (UUID) -> TerminalManagedAgentRestoreState
    /// Scrolls a local-document panel to a line, from 1. See
    /// `WebPanelRuntimeRegistry.requestLocalDocumentReveal`.
    private let revealDocumentLine: (UUID, Int) -> Bool
    private let terminalReadinessTimeout: Duration
    private let now: () -> Date
    /// Whether the next start of a coordinator with this agent is a direct
    /// session; see `CoordinatorDirectSessionSetting`.
    private let directSessionEnabled: (AgentKind) -> Bool
    /// What a terminal of the panel gets on top of the app's environment.
    private let terminalEnvironment: (UUID) -> [String: String]
    /// How long a direct session may take to pass its start checks: to
    /// answer the start requests, and then, for Claude Code, to report its
    /// start through Toastty's hooks.
    private let directSessionStartTimeout: Duration
    /// The coordinator's agent as a process of Toastty's own, while one
    /// runs. See `AgentDirectSession`.
    private var directSession: AgentDirectSession?
    /// A new process can report its conversation before it takes over.
    private var startingDirectSessionID: String?
    /// The direct session's messages whose turn has not ended, with who
    /// sent each, as `CoordinatorWorkspaceRecord` saves them. After a quit,
    /// or after the process ended by itself, they wait here for the next
    /// start of the conversation (`recoverDirectTurn`).
    private var directMessagesInTurn: [CoordinatorWorkspaceRecord.UnfinishedMessage] = []
    /// The messages of a `recoverDirectTurn` whose changes to the queue the
    /// queue file does not hold, because it could not be written. The record
    /// keeps them until the file can be written (`messagesInTurnToSave`).
    private var recoveredMessagesNotSaved: [CoordinatorWorkspaceRecord.UnfinishedMessage] = []
    /// The entry that this controller gives the direct session in this
    /// moment, so that the session's report of the message says whether a
    /// person sent it. A message that the session reports without it came
    /// from a paired phone.
    private var directSendInProgress: QueuedEntry?
    /// The message whose turn a quit or a crash cut off, while the chat
    /// says so: from the last start of the direct session's conversation
    /// until the user dismisses it, sends it again or sends another
    /// message. Saved, so a relaunch keeps it.
    @Published private(set) var cutOffMessage: CoordinatorWorkspaceRecord.UnfinishedMessage?
    /// The messages that paired devices queued for the direct session and
    /// that wait in its conversation's send queue, as that queue last
    /// reported them (`noteDeviceQueuedMessages`). Saved with the queue.
    private var deviceQueuedMessages: [DeviceQueuedMessage] = []
    /// The agent of the saved direct session's conversation, which the
    /// notice of `cutOffMessage` names. `nil` without a saved direct session.
    var directSessionAgent: AgentKind? {
        savedWorkspaceRecord?.directSession?.agentKind
    }

    /// Takes the direct session's observations and gives it its input. Set
    /// once the app has it. A coordinator whose direct session Toastty
    /// quit with resumes it then.
    var directSessionHost: (any DirectConversationSessionHost)? {
        didSet { resumeDirectSessionAfterRelaunch() }
    }

    private struct FailedStart {
        var workspaceID: UUID
        var reason: String
        /// The agent that has no plan sign-in, Claude Code or Codex; see
        /// `signIn`.
        var signInAgent: AgentKind?
        /// The agent ended by itself after its start: the direct session's
        /// process, or the agent in the coordinator's terminal. Its name,
        /// such as "Claude Code".
        var endedAgentName: String?
        /// Open can go on with that agent's conversation: Toastty has its
        /// transcript.
        var canResume = false
        /// After a failed Restart, Resume goes back to the agent that ended.
        var resumeAgent: AgentKind?
    }

    /// Waits for the end of the sign-in command in the coordinator's
    /// terminal, and then starts the agent again; see `signIn`.
    private var signInWatch: Task<Void, Never>? {
        didSet {
            let waits = signInWatch != nil
            if awaitsSignIn != waits { awaitsSignIn = waits }
        }
    }
    @Published private var awaitsSignIn = false
    /// Names the wait that `signInWatch` holds, so that a wait that was
    /// replaced does not clear the new one.
    private var signInWatchID: UUID?
    /// Counts the starts of the agent, so that the wait for a sign-in ends
    /// when another start came first.
    private var startCount = 0

    /// A terminal chosen for a start. `replacedPanelID` is the coordinator's
    /// terminal that closes once the agent runs in the new one.
    private struct StartTerminal {
        var panelID: UUID
        var tabID: UUID?
        var replacedPanelID: UUID?
    }

    /// One message that waits for the coordinator's prompt.
    struct QueuedEntry: Equatable, Identifiable {
        /// Names the message for its sender. A message typed through the
        /// agent's conversation is echoed there under this ID.
        let id: String
        let text: String
        /// A person sent it, from the chat's composer or from quick entry.
        /// Such an entry is saved until it is typed, so an app quit does
        /// not lose it.
        let byUser: Bool
        /// Toastty quit while it typed this entry, so the coordinator may
        /// have it already. It waits with the paused entries until the
        /// user sends it again or removes it.
        var typingWasInterrupted = false
        /// A direct session's process got this entry, Toastty quit before
        /// Claude took it, and Claude's transcript does not have it: the
        /// coordinator never got it. It waits with the paused entries until
        /// the user sends it again or removes it.
        var quitBeforeTaken = false
        /// The folders of attached files that the message owns, by name
        /// (`CoordinatorAttachments`): the one that Toastty made for its
        /// files, and the folders of the copies that it carried over from
        /// an Edit. Remove deletes these and no other. Neither its ID nor
        /// its text adds a folder. A paired device chooses the ID of its
        /// message, and both can name the folder of another message.
        let attachmentFolders: [String]
        /// The ID that the message was sent under before `recoverDirectTurn`
        /// gave it a new one: its sender's, such as a paired phone's
        /// request ID. `nil` for any other entry.
        var originalID: String?

        init(
            id: String,
            text: String,
            byUser: Bool,
            typingWasInterrupted: Bool = false,
            quitBeforeTaken: Bool = false,
            attachmentFolders: [String] = [],
            originalID: String? = nil
        ) {
            self.id = id
            self.text = text
            self.byUser = byUser
            self.typingWasInterrupted = typingWasInterrupted
            self.quitBeforeTaken = quitBeforeTaken
            self.originalID = originalID
            var folders: [String] = []
            for folder in attachmentFolders where folders.contains(folder) == false {
                folders.append(folder)
            }
            self.attachmentFolders = folders
        }

        /// "Steer now" may type it into a running turn: a message that the
        /// user wrote in the chat, also a reply and answers to offers. A quick entry message
        /// always waits for an open prompt, as messages from `coordinator
        /// send` and Toastty's digests do. The first line that Toastty
        /// writes on a message says which it is, also after a relaunch.
        var canBeSteered: Bool {
            guard byUser else { return false }
            switch CoordinatorMessageHeader.kind(of: text) {
            case .plain, .reply, .answers: return true
            case .digest, .fromSender, .quickEntry, .cardAnswerSent: return false
            }
        }
    }

    /// A message that reached the coordinator's terminal.
    struct TypedEntry: Equatable {
        let id: String
        let text: String
        /// The agent's conversation will show the message under `id`.
        let echoesInConversation: Bool
        /// It went into a running turn.
        var steered = false
    }

    /// Entries that wait for an open prompt, in the order they are typed.
    @Published private(set) var queuedEntries: [QueuedEntry] = []
    /// Entries that the user's Stop set aside. They are not typed, and do
    /// not hold later entries back, until `resumeQueue`.
    @Published private(set) var pausedEntries: [QueuedEntry] = []
    /// Names the newest Stop of the coordinator's turn, from any app, or
    /// the set-aside entries that a relaunch restored. Each changes it. A
    /// paired device's Resume presents the token it read, so a Resume that
    /// comes late cannot let go what a later Stop holds
    /// (`RemoteAccessService`). `nil` before the first.
    @Published private(set) var heldSetToken: String?
    /// Each message as it is typed, for a view that shows it until the
    /// agent's conversation does.
    let typedEntries = PassthroughSubject<TypedEntry, Never>()

    /// What the coordinator's chat shows. Set once the app has the
    /// conversation access the chat reads through.
    var chat: CoordinatorChatModel?
    /// The newest row of the coordinator's chat that the user read, on this
    /// Mac or on a paired device. The chat and Remote Access share it.
    let chatReadThrough: CoordinatorChatReadThrough

    /// The question whether to start the coordinator, in a run that asks it.
    var startOffer: CoordinatorStartOffer?

    /// The coordinator's panel shows its terminal in place of the chat.
    var showsTerminal: Bool {
        get { store.coordinatorShowsTerminal }
        set {
            guard store.coordinatorShowsTerminal != newValue else { return }
            store.coordinatorShowsTerminal = newValue
            ToasttyLog.info("Changed what the coordinator's panel shows", category: .tasks, metadata: [
                "shows": newValue ? "terminal" : "chat",
            ])
            if newValue {
                terminalKeyLog.start()
            } else {
                terminalKeyLog.stop()
            }
            logKeyboardOwnerAfterPanelChange()
        }
    }

    /// The record of the key presses that follow Show Terminal.
    private let terminalKeyLog = CoordinatorTerminalKeyLog()
    private var keyboardOwnerLog: Task<Void, Never>?

    /// Says in the log which view has the keyboard once the panel's change
    /// has settled. Show Terminal tries for about 0.2 seconds to give the
    /// terminal the keyboard, and says nothing when that does not work.
    private func logKeyboardOwnerAfterPanelChange() {
        keyboardOwnerLog?.cancel()
        keyboardOwnerLog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, Task.isCancelled == false else { return }
            var metadata = self.terminalLogFacts()
            metadata["keyboard_owner"] = self.terminalKeyLog.keyboardOwner()
            metadata["app_active"] = NSApp.isActive ? "true" : "false"
            ToasttyLog.info("The keyboard's owner after the coordinator's panel changed", category: .tasks, metadata: metadata)
        }
    }

    /// The coordinator's state that explains a key press or a hold in the log.
    private func terminalLogFacts() -> [String: String] {
        var facts = [
            "shows": showsTerminal ? "terminal" : "chat",
            "hold": hold?.rawValue ?? "none",
            "queued": String(queuedCount),
        ]
        if let summary = conversationSubscription?.snapshot(at: now())?.summary {
            facts["input"] = switch summary.inputAvailability {
            case .openPrompt: "open_prompt"
            case .localDraft: "local_draft"
            case .pendingInteraction(let ids): "pending_interaction:\(ids.count)"
            case .unavailable(let reason): "unavailable:\(reason.rawValue)"
            }
        }
        if let session, session.agent == .claude, let terminals {
            facts["claude_dialog"] = terminals.claudeDialogPlaceForLog(panelID: session.panelID)
        }
        return facts
    }

    /// The chat needs the shared transcript view, which needs macOS 15.
    /// On macOS 14 the coordinator's panel shows its terminal, and no
    /// switch is offered.
    static var systemSupportsChat: Bool {
        if #available(macOS 15.0, *) { return true }
        return false
    }

    /// Whether the chat can show at all. A test sets it to see the panel
    /// as macOS 14 shows it.
    var supportsChat = CoordinatorController.systemSupportsChat

    /// Whether the chat covers this terminal. Keyboard focus and clicks
    /// meant for a covered terminal go to the chat.
    func coversTerminal(panelID: UUID) -> Bool {
        supportsChat && chat != nil && showsTerminal == false && location?.panelID == panelID
    }

    /// The app's terminals, which give the coordinator's terminal the
    /// keyboard. Set by `connectKeyboard(to:)`.
    private weak var terminals: TerminalRuntimeRegistry?
    /// The Scratchpads that a card's shortcut opens. Set once the app has
    /// them.
    var scratchpadDocuments: ScratchpadDocumentStore?
    /// What had the keyboard before a Scratchpad preview opened beside the
    /// dock: closing the preview gives it back.
    weak var responderBeforeScratchpadPreview: NSResponder?
    // Workspace and window changes can schedule an automatic focus restore
    // during the switch. Keep the user's explicit request independent of it.
    private let showTerminalFocus: TerminalFocusCoordinator

    /// Connects the keyboard of the chat and the terminal under it:
    /// keyboard focus meant for the covered terminal goes to the chat's
    /// field, and Show Terminal gives the terminal the keyboard.
    func connectKeyboard(to terminals: TerminalRuntimeRegistry) {
        self.terminals = terminals
        terminals.coveringInputFocus = { [weak self] panelID in
            guard let self, self.coversTerminal(panelID: panelID) else { return nil }
            return { [weak self] in self?.chat?.focusComposer() ?? false }
        }
        terminals.keyPressObserver = { [weak self] panelID, press in
            guard let self, self.location?.panelID == panelID else { return }
            self.terminalKeyLog.record(press)
        }
        terminalKeyLog.isCoordinatorTerminal = { [weak self, weak terminals] responder in
            guard let panelID = self?.location?.panelID else { return false }
            return terminals?.isKeyboardFocusTarget(responder, panelID: panelID) ?? false
        }
        terminalKeyLog.terminalWindow = { [weak self, weak terminals] in
            guard let panelID = self?.location?.panelID else { return nil }
            return terminals?.terminalWindow(panelID: panelID)
        }
        terminalKeyLog.context = { [weak self] in self?.terminalLogFacts() ?? [:] }
    }

    /// Gives the workspace's focused panel the keyboard.
    func restoreWorkspaceKeyboard(workspaceID: UUID) {
        terminals?.scheduleWorkspaceFocusRestore(workspaceID: workspaceID, avoidStealingKeyboardFocus: false)
    }

    /// Show Terminal, in the chat's notice or in the panel's header: give
    /// the keyboard to the terminal as soon as its AppKit view is ready.
    func showTerminal() {
        showsTerminal = true
        guard let location, let panelID = location.panelID else { return }
        // policy.md beside it can have the focus.
        _ = store.send(.focusPanel(workspaceID: location.workspaceID, panelID: panelID))
        showTerminalFocus.scheduleFocusRestore(avoidStealingKeyboardFocus: false) { [weak self] in
            guard let self, self.showsTerminal, self.location == location,
                  self.store.state.selectedWindowID == location.windowID,
                  let workspace = self.store.selectedWorkspace(in: location.windowID),
                  workspace.id == location.workspaceID, workspace.focusedPanelID == panelID,
                  let terminals = self.terminals else { return true }
            return terminals.focusVisibleTerminalIfPossible(panelID: panelID)
        }
    }

    /// A composer focus request can run after the chat starts leaving.
    func presentsComposer(at host: CoordinatorChatModel.Host, panelID: UUID) -> Bool {
        guard let location, location.panelID == panelID,
              let window = store.window(id: location.windowID) else { return false }
        switch host {
        case .dock:
            return dockShows(in: location.windowID)
        case .panel:
            return coversTerminal(panelID: panelID) && !window.showsTasksView &&
                store.selectedWorkspace(in: window.id)?.focusedPanelID == panelID &&
                window.selectedWorkspaceID == location.workspaceID
        }
    }

    /// Reads and sends to agent conversations inside the app. Set once the
    /// app has it. Without it every agent gets its text through
    /// `CoordinatorSendGate`.
    var conversationAccess: (any LocalConversationAccess)? {
        didSet {
            syncConversationSubscription()
            drain()
        }
    }

    private static let rememberedTypedMessages = 500

    /// The controller's own subscription to the agent's conversation, and
    /// the task that follows its changes. See `syncConversationSubscription`.
    private var conversationSubscription: (any LocalConversationSubscription)?
    private var conversationObserver: Task<Void, Never>?
    private var typedMessageIDs: [String] = []
    /// The coordinator's workspace the queue was filled for. The queue goes
    /// with that workspace: entries never reach a coordinator opened later.
    private var queueWorkspaceID: UUID?
    /// The saved entry that Toastty types at this moment. It is saved
    /// before the text goes to the terminal: after a crash in that moment,
    /// the entry is not typed a second time without the user.
    private var typingEntryID: String?
    /// The queue as the file holds it, so that only a change is written.
    private var savedQueue: CoordinatorQueueSnapshot?
    private var lastDelivery: CoordinatorPromptFacts.Delivery?
    private var recheckTask: Task<Void, Never>?
    /// The one run of `CoordinatorFolder.prepareRepository` under way.
    private var repositoryPreparation: Task<Void, Never>?
    private var sessionObserver: AnyCancellable?
    private var storeObserverToken: UUID?

    /// Called after the coordinator's workspace was created, closed or
    /// replaced, with the workspace it is now.
    var onWorkspaceChange: ((UUID?) -> Void)?

    /// The workspace the coordinator's window showed before the full view
    /// opened, so that the dock can go back to it.
    private var workspaceBeforeFullView: UUID?

    /// `deliverText` types text plus Return into a terminal panel as
    /// programmatic input, which is not the user's own. `folder` defaults to
    /// `directoryURL` with the instructions Toastty ships.
    init(
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore,
        launcher: (any CoordinatorAgentLaunching)?,
        directoryURL: URL,
        folder: CoordinatorFolder? = nil,
        queueFileURL: URL? = nil,
        workspaceFileURL: URL? = nil,
        configLoader: @escaping () throws -> TasksConfig,
        trustFolder: @escaping @MainActor (_ profileID: String, _ directory: String) async -> Void = { _, _ in },
        deliverText: @escaping (String, UUID) -> TerminalInputDeliveryResult,
        promptState: @escaping (UUID) -> TerminalPromptState,
        managedAgentRestoreState: @escaping (UUID) -> TerminalManagedAgentRestoreState = { _ in .inactive },
        revealDocumentLine: @escaping (UUID, Int) -> Bool = { _, _ in false },
        terminalReadinessTimeout: Duration = .seconds(10),
        now: @escaping () -> Date = Date.init,
        defaults: UserDefaults? = nil,
        directSessionEnabled: @escaping (AgentKind) -> Bool = { _ in false },
        terminalEnvironment: @escaping (UUID) -> [String: String] = { _ in [:] },
        directSessionStartTimeout: Duration = .seconds(30),
        showTerminalFocus: TerminalFocusCoordinator = TerminalFocusCoordinator()
    ) {
        chatReadThrough = CoordinatorChatReadThrough(defaults: defaults)
        self.defaults = defaults
        instructionsNoticeHiddenArgv = defaults?.stringArray(forKey: Self.instructionsNoticeHiddenArgvKey)
        self.store = store
        self.sessionRuntimeStore = sessionRuntimeStore
        self.launcher = launcher
        self.folder = folder ?? CoordinatorFolder(directoryURL: directoryURL)
        self.attachments = CoordinatorAttachments(coordinatorDirectoryURL: directoryURL)
        self.queueFileURL = queueFileURL
        self.workspaceFileURL = workspaceFileURL
        self.configLoader = configLoader
        self.trustFolder = trustFolder
        self.deliverText = deliverText
        self.promptState = promptState
        self.managedAgentRestoreState = managedAgentRestoreState
        self.revealDocumentLine = revealDocumentLine
        self.terminalReadinessTimeout = terminalReadinessTimeout
        self.now = now
        self.directSessionEnabled = directSessionEnabled
        self.terminalEnvironment = terminalEnvironment
        self.directSessionStartTimeout = directSessionStartTimeout
        self.showTerminalFocus = showTerminalFocus
        // First, so that a coordinator whose mark the layout lost comes
        // back as one the layout restored.
        restoreWorkspaceMark()
        // A session that starts, ends a turn or stops can open the prompt
        // for the next queued entry. `sink` runs before the new value is
        // stored, so the queue is looked at on the next main-actor turn.
        // The end of a turn is found in the new value at once: each change
        // of the session store comes here on its own, also a failed turn
        // that a new turn follows at once.
        sessionObserver = sessionRuntimeStore.$sessionRegistry
            .sink { [weak self] registry in
                MainActor.assumeIsolated {
                    self?.noteTurnEnd(in: registry)
                    self?.noteTerminalAgentEnd(in: registry)
                    self?.checkInstructionsLimit(in: registry)
                    self?.endDirectSessionWithoutManagedSession(in: registry)
                }
                Task { @MainActor [weak self] in self?.drain() }
            }
        storeObserverToken = store.addActionAppliedObserver { [weak self] _, previousState, nextState in
            // The full view opened: the dock's way out of it goes back to
            // the workspace the user came from.
            if let coordinator = nextState.coordinator,
               nextState.selectedWorkspaceID(in: coordinator.windowID) == coordinator.workspaceID,
               let previousWorkspaceID = previousState.selectedWorkspaceID(in: coordinator.windowID),
               previousWorkspaceID != coordinator.workspaceID {
                self?.workspaceBeforeFullView = previousWorkspaceID
            }
            // The terminal saves the running agent's conversation, and a
            // change of it such as a new workspace scope, after the session
            // store's change.
            if let self, let coordinator = nextState.coordinator, let panelID = coordinator.panelID,
               let record = Self.resumeRecord(in: nextState, workspaceID: coordinator.workspaceID, panelID: panelID),
               record != Self.resumeRecord(in: previousState, workspaceID: coordinator.workspaceID, panelID: panelID),
               let running = self.sessionRuntimeStore.sessionRegistry.activeSession(for: panelID) {
                self.noteTerminalAgent(running, panelID: panelID, workspaceID: coordinator.workspaceID)
            }
            if previousState.coordinator != nextState.coordinator {
                self?.syncConversationSubscription()
                self?.saveWorkspaceRecord()
                // A direct session goes with its terminal panel.
                if let self, let directSession = self.directSession,
                   directSession.panelID != nextState.coordinator?.panelID, self.isStarting == false {
                    self.endDirectSession(directSession)
                }
            }
            let workspaceID = nextState.coordinatorWorkspaceID
            guard previousState.coordinatorWorkspaceID != workspaceID else { return }
            // The unfinished turn belonged to the conversation of the
            // coordinator that closed, as did its saved record.
            if previousState.coordinatorWorkspaceID != nil {
                self?.directMessagesInTurn = []
                self?.cutOffMessage = nil
            }
            // A coordinator opened later starts with the chat.
            self?.showsTerminal = false
            self?.onWorkspaceChange?(workspaceID)
            // The queue goes with its workspace: what waited for a closed
            // coordinator is dropped now, with its saved copy and files.
            Task { @MainActor [weak self] in self?.drain() }
        }
        restoreQueue()
        // A quit came between the two writes of `sendCutOffMessageAgain`:
        // the message waits in the queue already.
        if let cutOffMessage, (queuedEntries + pausedEntries).contains(where: { $0.id == Self.sentAgainID(of: cutOffMessage) }) {
            dismissCutOffMessage()
        }
        // A waiting message keeps the folders it owns: after an edit in
        // the chat, its files are under the ID of the message it was. It
        // also keeps each folder its text names, so the files are there
        // when it is typed; a name in a text only keeps a folder, and never
        // removes one.
        let owned = (queuedEntries + pausedEntries).flatMap(\.attachmentFolders)
            + unfinishedMessages.flatMap { $0.attachmentFolders ?? [] }
        self.attachments.removeExpired(
            keeping: foldersNamedByWaitingMessages(in: self.attachments.directoryURL).union(owned),
            now: now()
        )
        refreshFolderOfARestoredCoordinator()
        saveWorkspaceRecord()
    }

    /// The messages that the direct session's process got and that a quit
    /// can cut off, or did: the next start of the conversation puts them
    /// into the queue, or offers to send them again.
    private var unfinishedMessages: [CoordinatorWorkspaceRecord.UnfinishedMessage] {
        directMessagesInTurn + (cutOffMessage.map { [$0] } ?? [])
    }

    /// The folders in `directory` that the texts of the messages that wait
    /// for the coordinator name in paths, also of the `unfinishedMessages`.
    /// Files in them must stay. `directory` is the coordinator's attachments
    /// or the uploads of paired devices.
    func foldersNamedByWaitingMessages(in directory: URL) -> Set<String> {
        let texts = (queuedEntries + pausedEntries).map(\.text) + unfinishedMessages.map(\.text)
        return texts.reduce(into: []) { folders, text in
            folders.formUnion(CoordinatorAttachments.folders(in: directory, namedIn: text))
        }
    }

    /// Puts the coordinator's mark back on its workspace when the layout has
    /// none: a Toastty that does not know the coordinator, such as v0.9.2,
    /// saved the layout last. The reducer checks that the saved workspace
    /// can still hold the mark.
    private func restoreWorkspaceMark() {
        guard let workspaceFileURL else { return }
        savedWorkspaceRecord = CoordinatorWorkspaceRecord.load(from: workspaceFileURL)
        directMessagesInTurn = savedWorkspaceRecord?.directSession?.messagesInTurn ?? []
        cutOffMessage = savedWorkspaceRecord?.directSession?.cutOffMessage
        guard store.state.coordinator == nil, let saved = savedWorkspaceRecord,
              store.send(.restoreCoordinatorWorkspace(workspaceID: saved.workspaceID, panelID: saved.panelID)) else { return }
        ToasttyLog.warning("Restored the coordinator's mark, which the saved layout had lost", category: .tasks, metadata: [
            "workspace_id": saved.workspaceID.uuidString,
            "panel_id": store.state.coordinator?.panelID?.uuidString ?? "",
        ])
    }

    /// Saves where the coordinator lives now, or removes the file when
    /// there is no coordinator.
    private func saveWorkspaceRecord() {
        guard let workspaceFileURL else { return }
        let record = location.map { location in
            CoordinatorWorkspaceRecord(
                workspaceID: location.workspaceID,
                panelID: location.panelID,
                // The conversation belongs to its terminal panel.
                directSession: location.panelID != nil && location.panelID == savedWorkspaceRecord?.panelID
                    ? savedWorkspaceRecord?.directSession
                    : nil
            )
        }
        // The unfinished turn belongs to the saved conversation. Without it,
        // and without a process that reports its own, it is another
        // coordinator's.
        if record?.directSession == nil, directSession == nil {
            directMessagesInTurn = []
            cutOffMessage = nil
        }
        guard record != savedWorkspaceRecord else { return }
        do {
            if let record {
                try record.save(to: workspaceFileURL)
            } else {
                try CoordinatorWorkspaceRecord.remove(at: workspaceFileURL)
            }
            savedWorkspaceRecord = record
        } catch {
            ToasttyLog.warning("Could not save where the coordinator lives", category: .tasks, metadata: [
                "path": workspaceFileURL.path, "error": error.localizedDescription,
            ])
        }
    }

    /// After a relaunch, Toastty resumes the agent of a restored coordinator
    /// when its terminal comes up, and no start of this controller runs
    /// before that. The instruction files are written here, at launch, so
    /// the resumed agent reads the instructions of this Toastty. When they
    /// cannot be written, nothing is resumed: the terminal comes up without
    /// an agent, and the row says why until a start works.
    private func refreshFolderOfARestoredCoordinator() {
        guard let location else { return }
        do {
            try folder.prepareFiles()
        } catch {
            let reason = Self.startFailureReason(for: error)
            ToasttyLog.warning("Could not refresh the coordinator's folder at launch", category: .tasks, metadata: [
                "reason": reason,
            ])
            if let panelID = location.panelID {
                _ = store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: nil))
            }
            failedStart = FailedStart(workspaceID: location.workspaceID, reason: reason)
            return
        }
        Task { [weak self] in await self?.prepareRepository() }
    }

    deinit {
        recheckTask?.cancel()
        conversationObserver?.cancel()
        if let storeObserverToken {
            Task { @MainActor [store] in store.removeActionAppliedObserver(storeObserverToken) }
        }
    }

    // MARK: - State

    var location: CoordinatorLocation? {
        store.state.coordinator
    }

    /// Toastty is starting the agent of the current coordinator.
    var isStarting: Bool {
        startingWorkspaceID != nil && startingWorkspaceID == location?.workspaceID
    }

    var configuredFableEffort: String? {
        guard let config = try? configLoader().coordinator, config.agent == AgentKind.claude.rawValue else { return nil }
        return config.effort
    }

    func claudeRecoveryHold(_ source: SessionRecord) -> ClaudeRecoveryHold? {
        // The recovery types a resume command into the agent's terminal.
        // A direct session's agent does not run there.
        guard directSession?.sessionID != source.sessionID,
              let launcher = launcher as? AgentLaunchService else { return .requiresTerminal }
        guard !isStarting else { return .coordinatorStarting }
        guard session?.sessionID == source.sessionID else { return .sessionChanged }
        _ = syncConversationSubscription()
        if case .failure(let reason) = launcher.claudeRecoveryPrompt(source: source) { return reason }
        return nil
    }

    func confirmedClaudeRecovery(sessionID: String, nativeID: UUID, model: String) -> Bool {
        guard let launcher = launcher as? AgentLaunchService,
              let source = session, source.sessionID == sessionID, source.status?.kind != .error,
              launcher.recoveredClaudeHasModel(sessionID: sessionID, panelID: source.panelID, nativeID: nativeID, model: model),
              let summary = syncConversationSubscription()?.snapshot(at: now())?.summary,
              case .openPrompt = summary.inputAvailability else { return false }
        return true
    }

    func isRunningFallbackClaude(_ source: SessionRecord, nativeID: UUID) -> Bool {
        guard let binding = sessionRuntimeStore.nativeSessionBindingConfirmation(for: source.sessionID),
              UUID(uuidString: binding.nativeSessionID) == nativeID,
              let summary = syncConversationSubscription()?.snapshot(at: now())?.summary else { return false }
        return summary.executionProfile?.modelIdentifier == ClaudeFableQuota.fallbackModel
    }

    /// Automatic recovery uses a native resume. Restart Coordinator is a
    /// separate user action that starts a fresh conversation.
    func resumeClaudeAfterQuota(
        source: SessionRecord, nativeID: UUID, model: String, effort: String?,
        beforeRetiring: @MainActor (UUID) -> Void
    ) async throws -> AgentLaunchResult {
        if let hold = claudeRecoveryHold(source) { throw hold }
        guard let launcher = launcher as? AgentLaunchService else { throw ClaudeRecoveryHold.requiresTerminal }
        startingWorkspaceID = source.workspaceID
        defer {
            if startingWorkspaceID == source.workspaceID { startingWorkspaceID = nil }
            drain()
        }
        let launch = try await launcher.resumeClaudeAfterQuota(
            source: source, nativeID: nativeID, model: model, effort: effort,
            environment: CoordinatorFolder.gitEnvironment(for: folder.directoryURL),
            isCoordinator: true,
            checkStillEligible: {
                guard self.location?.workspaceID == source.workspaceID,
                      self.session?.sessionID == source.sessionID else { throw ClaudeRecoveryHold.sessionChanged }
            },
            adoptPanel: { panelID, _ in
                guard self.store.send(.setCoordinatorPanel(panelID: panelID)) else {
                    throw CoordinatorError("Toastty could not attach the recovered coordinator terminal.")
                }
                beforeRetiring(panelID)
            }
        )
        let (subscription, _) = try await launcher.waitForRecoveredClaude(launch, nativeID: nativeID, model: model)
        subscription.cancel()
        return launch
    }

    /// Why the last start of the current coordinator's agent did not work.
    var startFailure: String? {
        guard let failedStart, failedStart.workspaceID == location?.workspaceID else { return nil }
        return failedStart.reason
    }

    private var startFailureNeedsSignIn: Bool { startFailureSignInAgent != nil }

    /// The agent whose missing sign-in made the last start fail, or made
    /// the agent end.
    private var startFailureSignInAgent: AgentKind? {
        guard let failedStart, failedStart.workspaceID == location?.workspaceID else { return nil }
        return failedStart.signInAgent
    }

    /// The name of the coordinator's agent, such as "Claude Code", when it
    /// ended by itself and no agent runs or starts since: a direct
    /// session's process, or the agent in the coordinator's terminal.
    var endedAgentName: String? {
        guard let failedStart, failedStart.workspaceID == location?.workspaceID,
              let name = failedStart.endedAgentName else { return nil }
        return session == nil && isStarting == false ? name : nil
    }

    /// The coordinator's agent ended by itself, and Resume can go on with
    /// its conversation (`UserCommand.resume`).
    var canResumeEndedAgent: Bool {
        endedAgentName != nil && failedStart?.canResume == true
    }

    /// The chat keeps the rows of the conversation that has left Toastty's
    /// list: its agent ended by itself, or Resume goes on with it now. Until
    /// the next start, or until the resumed agent's conversation is back.
    var keepsEndedConversation: Bool {
        endedAgentName != nil || (isStarting && startsResume)
    }

    // MARK: - What a paired device's chat says

    /// Why the coordinator's agent does not run, while none starts: it
    /// ended by itself, as a direct session's process or in the
    /// coordinator's terminal, or its last start failed. It is what the
    /// chat's notice says, also on a paired device.
    var endedAgentReason: String? {
        guard session == nil, isStarting == false, let failedStart,
              failedStart.workspaceID == location?.workspaceID else { return nil }
        return failedStart.reason
    }

    /// A paired device's Resume goes on with the conversation: the agent
    /// ended by itself, and Toastty has its transcript.
    ///
    /// Not after a lost sign-in: a start without the sign-in fails again,
    /// and the Mac offers Sign In in its place.
    var canResumeEndedAgentFromDevice: Bool {
        endedAgentReason != nil && canResumeEndedAgent && startFailureNeedsSignIn == false
    }

    /// Sends when what a paired device's chat says beyond the queue may
    /// have changed: the cut-off turn, or the end and the start of the
    /// coordinator's agent.
    var deviceNoticeChanges: AnyPublisher<Void, Never> {
        Publishers.Merge3(
            $cutOffMessage.dropFirst().map { _ in () },
            $failedStart.dropFirst().map { _ in () },
            $startingWorkspaceID.dropFirst().map { _ in () }
        ).eraseToAnyPublisher()
    }

    /// Resume from a paired device's chat: as `UserCommand.resume`. A
    /// failure shows no alert on the Mac and offers no other agent there:
    /// nobody may sit at the Mac, and the chat's notice says why the start
    /// failed. Returns false when there is nothing to resume.
    @discardableResult
    func resumeEndedAgentFromDevice() -> Bool {
        guard canResumeEndedAgentFromDevice else { return false }
        perform(
            .resume,
            presentFailure: { title, message in
                ToasttyLog.warning("A paired device's Resume of the coordinator failed", category: .tasks, metadata: [
                    "title": title, "reason": message,
                ])
            },
            offerAgent: { _, _, _, _ in false }
        )
        return true
    }

    /// The agent session in the coordinator's terminal, while one runs.
    var session: SessionRecord? {
        location?.panelID.flatMap { sessionRuntimeStore.sessionRegistry.activeSession(for: $0) }
    }

    /// The running Codex coordinator may read only Codex's default share
    /// of its instructions: its profile's arguments could not take the
    /// raised `project_doc_max_bytes` (`CoordinatorFolder.codexProjectDocMaxBytes`).
    /// False for that argv once the user chose not to see this again.
    var mayReadPartOfItsInstructions: Bool {
        guard let session, let check = instructionsLimitCheck, check.sessionID == session.sessionID,
              let argv = check.argvLackingLimit else { return false }
        return argv != instructionsNoticeHiddenArgv
    }

    /// Hides the notice for the current profile argv, also after a
    /// relaunch. A profile with another argv is checked again.
    func hideInstructionsNotice() {
        guard let argv = instructionsLimitCheck?.argvLackingLimit else { return }
        instructionsNoticeHiddenArgv = argv
        defaults?.set(argv, forKey: Self.instructionsNoticeHiddenArgvKey)
    }

    /// Checks a session of the coordinator once, as it starts or resumes,
    /// so the result is the profile that the launch used, not one that the
    /// user edits later.
    private func checkInstructionsLimit(in registry: SessionRegistry) {
        guard let panelID = location?.panelID, let record = registry.activeSession(for: panelID),
              instructionsLimitCheck?.sessionID != record.sessionID else { return }
        let argv = record.agent == .codex
            ? launcher?.codexArgvLackingProjectDocMaxBytes(profileID: record.agent.rawValue)
            : nil
        instructionsLimitCheck = (record.sessionID, argv)
    }

    /// `policy.md` in this Toastty instance's coordinator folder, under its
    /// runtime home, or `nil` when no file is there. The folder outlives
    /// the coordinator's workspace, so the policy can be there while no
    /// coordinator is open. Tasks read its Agents section to choose models
    /// for their own child tasks and subagents.
    var policyFileURL: URL? {
        let url = folder.directoryURL.appending(path: CoordinatorFolder.policyFileName, directoryHint: .notDirectory)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// `nil` when there is no coordinator.
    var status: Status? {
        guard let location else { return nil }
        let session = session
        let isStarting = isStarting || session?.isStartingRestore == true || (session == nil && awaitsRestore(location))
        return Status(
            location: location,
            agentState: session?.isStartingRestore == true || session == nil && isStarting
                ? .starting : (session != nil ? .running : .notRunning),
            session: session,
            startFailure: session == nil && isStarting == false ? startFailure : nil,
            startFailureNeedsSignIn: session == nil && isStarting == false && startFailureNeedsSignIn,
            awaitsSignIn: session == nil && isStarting == false && awaitsSignIn,
            queuedCount: queuedEntries.count + pausedEntries.count,
            hold: queuedEntries.isEmpty ? nil : hold,
            agentIsDirectSession: session.map { sessionRuntimeStore.isDirectSession(sessionID: $0.sessionID) }
                ?? (directSession != nil || (self.isStarting && startsDirectSession))
        )
    }

    /// The terminal registry owns the restore from before surface creation
    /// through command handoff. Its shell can show a prompt during that time.
    private func awaitsRestore(_ location: CoordinatorLocation) -> Bool {
        guard let panelID = location.panelID else { return false }
        return managedAgentRestoreState(panelID) == .pending
    }

    /// The coordinator's agent conversation is new, so it has no history:
    /// Toastty starts its agent or started it in this run, or no agent runs
    /// and the terminal has no conversation saved to resume. A conversation
    /// that a relaunch resumes is not new.
    var hasNewConversation: Bool {
        guard let location else { return false }
        // A start that resumes an ended agent's conversation goes on with it.
        if isStarting, startsResume { return false }
        guard let session else {
            return isStarting || hasSavedConversation(location) == false
        }
        // While Toastty starts it, the session may show before the start
        // returns its ID.
        return session.sessionID == startedSessionID || isStarting
    }

    /// The terminal has an agent conversation that Toastty saved to resume.
    private func hasSavedConversation(_ location: CoordinatorLocation) -> Bool {
        guard let panelID = location.panelID,
              case .terminal(let terminal)? = store.state.workspacesByID[location.workspaceID]?.panelState(for: panelID)
        else { return false }
        return terminal.resumeRecord != nil
    }

    /// Notes the agent session that Toastty started, whose conversation is
    /// new.
    func noteStartedSession(_ sessionID: String) {
        startedSessionID = sessionID
    }

    // MARK: - The dock

    /// The chat can show, in the full view or in the dock.
    var chatIsAvailable: Bool {
        supportsChat && chat != nil
    }

    /// Whether the dock shows in `windowID` now.
    func dockShows(in windowID: UUID) -> Bool {
        guard let window = store.window(id: windowID) else { return false }
        return CoordinatorDockPresentation.showsDock(window: window, coordinator: location, chatAvailable: chatIsAvailable)
    }

    /// Opens the dock in the coordinator's window. From the full view, the
    /// window goes back to the workspace it showed before, or else to the
    /// first workspace in the sidebar. `focusComposer` gives the dock's
    /// field the keyboard. Returns whether the dock shows.
    @discardableResult
    func showDock(focusComposer: Bool) -> Bool {
        guard chatIsAvailable, let location, let window = store.window(id: location.windowID) else { return false }
        if window.selectedWorkspaceID == location.workspaceID {
            guard let workspaceID = CoordinatorDockPresentation.workspaceLeavingFullView(
                state: store.state,
                coordinator: location,
                previousWorkspaceID: workspaceBeforeFullView
            ) else { return false }
            _ = store.send(.setCoordinatorDockVisible(windowID: location.windowID, visible: true))
            _ = store.selectWorkspace(
                windowID: location.windowID,
                workspaceID: workspaceID,
                preferringUnreadSessionPanelIn: sessionRuntimeStore
            )
        } else {
            _ = store.send(.setCoordinatorDockVisible(windowID: location.windowID, visible: true))
        }
        if focusComposer {
            chat?.requestComposerFocus(host: .dock)
        }
        ToasttyLog.info("Showed the coordinator's dock", category: .tasks)
        return dockShows(in: location.windowID)
    }

    /// The dock's field has the keyboard in `windowID`.
    func dockHasKeyboard(in windowID: UUID) -> Bool {
        dockShows(in: windowID) && chat?.composerHasKeyboard(host: .dock) == true
    }

    /// Gives the dock's field the keyboard, when the dock shows in
    /// `windowID`. Returns whether the dock shows.
    func focusDockComposer(in windowID: UUID) -> Bool {
        guard dockShows(in: windowID), let chat else { return false }
        chat.requestComposerFocus(host: .dock)
        return true
    }

    func hideDock() {
        guard let location else { return }
        _ = store.send(.setCoordinatorDockVisible(windowID: location.windowID, visible: false))
    }

    /// The dock's toolbar button and sidebar row: hides a dock that shows,
    /// and otherwise shows it with the keyboard in its field.
    func toggleDock() {
        guard let location else { return }
        if dockShows(in: location.windowID) {
            hideDock()
        } else {
            showDock(focusComposer: true)
        }
    }

    /// What Cmd+Shift+K does now, in the coordinator's window. `nil`
    /// without a coordinator.
    var dockShortcutAction: CoordinatorDockPresentation.ShortcutAction? {
        guard let location, let window = store.window(id: location.windowID) else { return nil }
        // The full view's chat shows only in the coordinator's tab, and
        // not while focus mode shows another panel.
        let panelIsDisplayed = location.panelID.map { panelID in
            store.state.workspacesByID[location.workspaceID]?.panelIsDisplayedInSelectedTab(panelID) == true
        } ?? false
        let fullViewChatOnScreen = chatIsAvailable
            && panelIsDisplayed
            && showsTerminal == false
            && window.selectedWorkspaceID == location.workspaceID
            && window.showsTasksView == false
        return CoordinatorDockPresentation.shortcutAction(
            dockShows: dockShows(in: location.windowID),
            dockHasKeyboard: chat?.composerHasKeyboard(host: .dock) == true,
            fullViewChatOnScreen: fullViewChatOnScreen,
            fullViewHasKeyboard: chat?.composerHasKeyboard(host: .panel) == true
        )
    }

    /// Cmd+Shift+K: the keyboard goes to the chat's field, in the dock or
    /// in the full view. Only when the dock's field has it already does
    /// the dock hide.
    func performDockShortcut() {
        guard let location, let action = dockShortcutAction else { return }
        ToasttyLog.info("Ran the coordinator's dock shortcut", category: .tasks, metadata: ["action": "\(action)"])
        switch action {
        case .showDock:
            showDock(focusComposer: true)
        case .hideDock:
            hideDock()
        case .focusDock:
            chat?.requestComposerFocus(host: .dock)
        case .focusFullView:
            // Another panel in the coordinator's workspace, such as
            // policy.md, can have the focus.
            if let panelID = location.panelID {
                _ = store.send(.focusPanel(workspaceID: location.workspaceID, panelID: panelID))
            }
            chat?.requestComposerFocus(host: .panel)
        }
    }

    /// Files were dropped on the full view's chat: its window and workspace
    /// are selected, and the coordinator's panel takes the focus, as a
    /// terminal does for a file dropped on it.
    func focusPanelForDrop() {
        guard let location, let panelID = location.panelID else { return }
        _ = store.focusDroppedFilePanel(windowID: location.windowID, workspaceID: location.workspaceID, panelID: panelID)
    }

    /// Opens the coordinator's workspace, where the chat shows in full.
    /// `showingTerminal` shows its terminal in place of the chat, with the
    /// keyboard, for an answer that only the terminal takes.
    func openFullView(showingTerminal: Bool = false) {
        guard let location else { return }
        if showingTerminal {
            showsTerminal = true
        }
        _ = store.selectWorkspace(
            windowID: location.windowID,
            workspaceID: location.workspaceID,
            preferringUnreadSessionPanelIn: sessionRuntimeStore
        )
        if showingTerminal {
            showTerminal()
        }
    }

    /// A click on a task's chip in the chat: the task's space opens, and
    /// the chat stays beside it in the dock.
    func openTaskSpaceFromChat(workspaceID: UUID, fallbackWindowID: UUID) {
        if let location {
            _ = store.send(.setCoordinatorDockVisible(windowID: location.windowID, visible: true))
        }
        TaskActions.openTaskSpace(
            workspaceID: workspaceID,
            fallbackWindowID: fallbackWindowID,
            store: store,
            sessionRuntimeStore: sessionRuntimeStore
        )
    }

    /// A stopped card's Show Terminal: the terminal that waits, in its own
    /// window and task space, with the keyboard, and the chat beside it in
    /// the dock. One navigation to the panel itself, so no other unread
    /// panel of the task space is opened and marked read on the way.
    @discardableResult
    func showTaskTerminalFromChat(panelID: UUID) -> Bool {
        if let location {
            _ = store.send(.setCoordinatorDockVisible(windowID: location.windowID, visible: true))
        }
        guard store.focusPanel(containing: panelID) else { return false }
        terminals?.takeKeyboardFocus(panelID: panelID)
        return true
    }

    // MARK: - Open and restart

    /// Creates the coordinator's workspace on first use, selects it when
    /// `select` is set, and starts the agent when none runs. A terminal that
    /// is busy with something else is left alone: the call then fails, and
    /// Restart replaces that terminal.
    ///
    /// `agent` starts this coordinator's agent with that profile, with its
    /// own model and effort, in place of `[coordinator]` in tasks.toml.
    @discardableResult
    func open(windowID requestedWindowID: UUID? = nil, select: Bool = true, agent: String? = nil) async throws -> StartResult {
        try checkAgentBeforeCreatingWorkspace(agent)
        let createdWorkspace = try createWorkspaceIfNeeded(windowID: requestedWindowID)
        guard let location else {
            throw CoordinatorError("Toastty could not create the coordinator's workspace.")
        }
        if select {
            _ = store.selectWorkspace(
                windowID: location.windowID,
                workspaceID: location.workspaceID,
                preferringUnreadSessionPanelIn: sessionRuntimeStore
            )
        }
        if let session {
            return StartResult(location: location, createdWorkspace: createdWorkspace, startedAgent: false, sessionID: session.sessionID)
        }
        // A start under way, or the resume after a relaunch, gets the agent.
        // So does the end of a sign-in that runs in the terminal: a start
        // before it would fail, and would end the wait for it.
        guard isStarting == false, awaitsRestore(location) == false, signInWatch == nil else {
            return StartResult(location: location, createdWorkspace: createdWorkspace, startedAgent: false, sessionID: nil)
        }
        let sessionID = try await startAgent(location, replacingBusyTerminal: false, agent: agent)
        return StartResult(
            location: self.location ?? location,
            createdWorkspace: createdWorkspace,
            startedAgent: true,
            sessionID: sessionID
        )
    }

    /// Starts a fresh agent session in the coordinator's workspace. An agent
    /// that still runs is ended: the new session gets a new terminal, and
    /// once it runs there the old terminal closes. A start that fails leaves
    /// the old agent alone. A terminal at its shell prompt is used again.
    @discardableResult
    func restart(windowID requestedWindowID: UUID? = nil, agent: String? = nil) async throws -> StartResult {
        guard isStarting == false else {
            throw CoordinatorError("The coordinator is already starting.")
        }
        try checkAgentBeforeCreatingWorkspace(agent)
        let createdWorkspace = try createWorkspaceIfNeeded(windowID: requestedWindowID)
        guard let location else {
            throw CoordinatorError("Toastty could not create the coordinator's workspace.")
        }
        let sessionID = try await startAgent(location, replacingBusyTerminal: true, agent: agent)
        return StartResult(
            location: self.location ?? location,
            createdWorkspace: createdWorkspace,
            startedAgent: true,
            sessionID: sessionID
        )
    }

    /// What a person asks of the coordinator from a menu, the command
    /// palette, the chat or the question at launch.
    enum UserCommand: Equatable {
        case open
        case restart
        /// Sign In on the notice of a start that failed for no sign-in.
        case signIn
        /// Continue in Terminal, for a coordinator that is a direct session.
        case continueInTerminal
        /// Open from the chat after the direct session's process ended by
        /// itself: it goes on with that conversation, and leaves the
        /// selected workspace as it is.
        case resume

        var failureTitle: String {
            switch self {
            case .open: "Unable to Start the Coordinator"
            case .restart: "Unable to Restart the Coordinator"
            case .signIn: "Unable to Start the Sign-In"
            case .continueInTerminal: "Unable to Continue in the Terminal"
            case .resume: "Unable to Resume the Coordinator"
            }
        }
    }

    /// Shows why the coordinator's agent did not start, and offers an
    /// installed agent in its place, on the window of the command when it
    /// has one. Returns true when the person chose to start with that agent.
    typealias AgentChoicePresenter = @MainActor (
        _ title: String,
        _ message: String,
        _ choice: CoordinatorAgentChoice,
        _ windowID: UUID?
    ) async -> Bool

    /// Runs a person's command, and shows why when it did not work. When
    /// the configured agent is not installed and another one is, the
    /// failure offers to start with that one. The task's value is whether
    /// the coordinator's agent runs, or was already running, at the end.
    @discardableResult
    func perform(
        _ command: UserCommand,
        windowID: UUID? = nil,
        presentFailure: @escaping @MainActor (String, String) -> Void = TaskActions.presentFailure,
        offerAgent: @escaping AgentChoicePresenter = CoordinatorController.presentAgentChoice
    ) -> Task<Bool, Never> {
        Task { @MainActor in
            do {
                try await run(command, windowID: windowID, agent: nil)
                return true
            } catch let error as CoordinatorError {
                guard let choice = error.alternativeAgent else {
                    presentFailure(command.failureTitle, error.message)
                    return false
                }
                guard await offerAgent(
                    command.failureTitle,
                    error.message + "\n\n" + Self.agentChoiceText(choice),
                    choice,
                    windowID
                ) else { return false }
                do {
                    try await run(command, windowID: windowID, agent: choice.profileID)
                    return true
                } catch {
                    presentFailure(command.failureTitle, error.localizedDescription)
                    return false
                }
            } catch {
                presentFailure(command.failureTitle, error.localizedDescription)
                return false
            }
        }
    }

    private func run(_ command: UserCommand, windowID: UUID?, agent: String?) async throws {
        switch command {
        case .open: try await open(windowID: windowID, agent: agent)
        case .restart: try await restart(windowID: windowID, agent: agent)
        case .signIn, .continueInTerminal:
            do {
                if command == .signIn {
                    try signIn()
                } else {
                    try await continueInTerminal()
                }
            } catch {
                // The alert shows the reason. The log keeps it.
                ToasttyLog.warning("The coordinator refused a command for its terminal", category: .tasks, metadata: [
                    "command": command == .signIn ? "sign_in" : "continue_in_terminal",
                    "reason": error.localizedDescription,
                ])
                throw error
            }
        case .resume:
            let resumeAgent = failedStart?.workspaceID == location?.workspaceID ? failedStart?.resumeAgent : nil
            try await open(windowID: windowID, select: false, agent: agent ?? resumeAgent?.rawValue)
        }
    }

    /// What the alert adds below the failure when it offers `choice`.
    static func agentChoiceText(_ choice: CoordinatorAgentChoice) -> String {
        "\(startButtonTitle(choice)) starts the coordinator with \(choice.displayName) now, with its own model and effort. "
            + "Toastty does not change tasks.toml, so a later start tries \(choice.configuredProfileID) again."
    }

    static func startButtonTitle(_ choice: CoordinatorAgentChoice) -> String {
        "Start with \(choice.displayName)"
    }

    /// The failure as an alert with a button that starts with `choice`. It
    /// is a sheet on the window, or an app-modal alert from
    /// `ModalDialogQueue` without a window, so that the main actor, and with
    /// it Toastty's socket, keeps working while the alert waits for an answer.
    static func presentAgentChoice(
        title: String,
        message: String,
        choice: CoordinatorAgentChoice,
        windowID: UUID?
    ) async -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addConfiguredButton(withTitle: startButtonTitle(choice), behavior: .defaultAction)
        alert.addConfiguredButton(withTitle: "Cancel", behavior: .cancelAction)
        alert.window.setAccessibilityIdentifier("coordinator.agent-not-installed")
        guard let window = windowID.flatMap(AgentLaunchUI.window(for:)) ?? NSApp.keyWindow ?? NSApp.mainWindow else {
            // Without a window, the alert is app-modal and opens in its turn.
            return await ModalDialogQueue.run { alert.runModal() } == .alertFirstButtonReturn
        }
        let response = await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
        }
        return response == .alertFirstButtonReturn
    }

    // MARK: - Documents

    /// Shows one of the coordinator's files, such as `policy.md`, in the
    /// coordinator's workspace, in the right panel of the tab that holds the
    /// coordinator's terminal, so the chat stays in view; the user can read
    /// and edit it there. The workspace and that tab become the selected
    /// ones, and a panel that already shows the file is used again. A
    /// missing file is created first, as at a start. The ledger shows its
    /// last line, also in a panel that was open already: the file grew
    /// since.
    func openDocument(_ document: CoordinatorDocument) throws {
        guard let location else {
            throw CoordinatorError("There is no coordinator. Open Coordinator first.")
        }
        let directory = try preparedDirectory()
        let path = URL(filePath: directory, directoryHint: .isDirectory)
            .appending(path: document.fileName, directoryHint: .notDirectory)
            .path
        _ = store.selectWorkspace(
            windowID: location.windowID,
            workspaceID: location.workspaceID,
            preferringUnreadSessionPanelIn: nil
        )
        // Each tab has its own right panel.
        if let panelID = location.panelID,
           let tabID = store.state.workspacesByID[location.workspaceID]?.tabID(containingPanelID: panelID) {
            _ = store.send(.selectWorkspaceTab(workspaceID: location.workspaceID, tabID: tabID))
        }
        guard let outcome = store.createLocalDocumentPanelOutcome(
            workspaceID: location.workspaceID,
            request: LocalDocumentPanelCreateRequest(
                filePath: path,
                placementOverride: .rightPanel,
                formatOverride: .markdown
            )
        ) else {
            throw CoordinatorError("Toastty could not open \(path).")
        }
        if document.opensAtLastLine,
           let text = try? String(contentsOfFile: path, encoding: .utf8) {
            _ = revealDocumentLine(outcome.panelID, Self.lastLineNumber(of: text))
        }
    }

    /// The number of the text's last line, from 1, as the document panel
    /// counts lines (`contentLines` in `LocalDocumentPanelApp.tsx`): `\r\n`
    /// and `\r` end a line as `\n` does, and a line end at the end of the
    /// text starts no line.
    static func lastLineNumber(of text: String) -> Int {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let newline = UInt8(ascii: "\n")
        var count = normalized.utf8.reduce(0) { $1 == newline ? $0 + 1 : $0 }
        if normalized.utf8.last != newline { count += 1 }
        return max(count, 1)
    }

    /// A start that would make the coordinator's workspace checks its agent
    /// first, so that an agent that is not installed leaves no workspace
    /// and no folder behind. A start in a workspace that exists checks it
    /// in `launchAgent`, and the workspace shows why it failed.
    private func checkAgentBeforeCreatingWorkspace(_ agent: String?) throws {
        guard store.state.coordinator == nil else { return }
        _ = try startConfiguration(agent: agent)
    }

    /// The agent, model and effort that a start uses, once Toastty found
    /// the agent's command. `agent` replaces `[coordinator]`, with the
    /// profile's own model and effort: a model set for one agent does not
    /// fit another.
    private func startConfiguration(agent: String?) throws -> TasksConfig.Coordinator {
        guard let launcher else {
            throw CoordinatorError("The agent launcher is not available.")
        }
        var config: TasksConfig.Coordinator
        do {
            config = try configLoader().coordinator
        } catch {
            throw CoordinatorError(error.localizedDescription)
        }
        if let agent, agent != config.agent {
            config = TasksConfig.Coordinator(agent: agent)
        }
        try Self.checkInstalled(config.agent, launcher: launcher, choosingFrom: Self.agentChoices)
        return config
    }

    /// The agents that a start offers in place of one that is not
    /// installed, in this order: the two that Toastty sets up for the
    /// coordinator, Claude's folder trust and Codex's instruction size.
    static let agentChoices = [AgentKind.claude.rawValue, AgentKind.codex.rawValue]

    /// Throws, with the first installed agent of `choices` as the
    /// alternative, when the profile's command is not installed or no
    /// profile has the ID. A command that Toastty cannot check, such as a
    /// relative path, is left to the launch.
    static func checkInstalled(
        _ profileID: String,
        launcher: any CoordinatorAgentLaunching,
        choosingFrom choices: [String]
    ) throws {
        var message: String
        do {
            let state = try launcher.profileExecutableState(profileID: profileID)
            switch state.failure {
            case nil, .explicitPathNotAbsolute?:
                return
            case .commandNotFound?:
                message = "The coordinator's agent \(profileID) is not installed: Toastty did not find the \(state.command.isEmpty ? profileID : state.command) command. Install it, or set"
            case .explicitPathNotExecutable?:
                message = "The coordinator's agent \(profileID) is not installed: \(state.command) is not a program that can run. Install it, or set"
            }
        } catch {
            message = "The coordinator's agent \(profileID) is not an agent profile. Set"
        }
        let alternative = choices.lazy
            .filter { $0 != profileID }
            .compactMap { choice -> CoordinatorAgentChoice? in
                guard let state = try? launcher.profileExecutableState(profileID: choice),
                      state.executablePath != nil else { return nil }
                return CoordinatorAgentChoice(profileID: choice, displayName: state.displayName, configuredProfileID: profileID)
            }
            .first
        message += " agent under [coordinator] in ~/.toastty/tasks.toml to an agent profile that is installed"
        if let alternative {
            message += ", such as \(alternative.profileID)"
        }
        message += "."
        throw CoordinatorError(message, alternativeAgent: alternative)
    }

    private func createWorkspaceIfNeeded(windowID requestedWindowID: UUID?) throws -> Bool {
        guard store.state.coordinator == nil else { return false }
        guard let windowID = requestedWindowID ?? store.state.selectedWindowID ?? store.state.windows.first?.id,
              store.window(id: windowID) != nil else {
            throw CoordinatorError("Toastty has no open window for the coordinator.")
        }
        let directory = try preparedDirectory()
        guard store.send(.createCoordinatorWorkspace(
            windowID: windowID,
            workspaceID: UUID(),
            panelID: UUID(),
            terminalCWD: directory
        )) else {
            throw CoordinatorError("Toastty could not create the coordinator's workspace.")
        }
        ToasttyLog.info("Created the coordinator's workspace", category: .tasks, metadata: [
            "workspace_id": store.state.coordinatorWorkspaceID?.uuidString ?? "none",
            "directory": directory,
        ])
        return true
    }

    /// The coordinator's folder with its files in place. An agent never
    /// starts without the instructions of this Toastty.
    private func preparedDirectory() throws -> String {
        try folder.prepareFiles()
    }

    /// Makes the folder a git repository when it is none. Calls that
    /// overlap wait for the same run.
    private func prepareRepository() async {
        if let repositoryPreparation {
            await repositoryPreparation.value
            return
        }
        let folder = folder
        let preparation = Task { await folder.prepareRepository() }
        repositoryPreparation = preparation
        await preparation.value
        repositoryPreparation = nil
    }

    private func startAgent(_ location: CoordinatorLocation, replacingBusyTerminal: Bool, agent: String?) async throws -> String {
        let workspaceID = location.workspaceID
        let previousDirectSession = directSession
        startingWorkspaceID = workspaceID
        failedStart = nil
        startCount += 1
        defer {
            if startingWorkspaceID == workspaceID {
                startingWorkspaceID = nil
                startsDirectSession = false
                startsResume = false
            }
            drain()
        }
        do {
            let sessionID = try await launchAgent(location, replacingBusyTerminal: replacingBusyTerminal, agent: agent)
            // The new agent's conversation is the one to go on with now.
            endedTerminalConversation = nil
            return sessionID
        } catch {
            let reason = Self.startFailureReason(for: error)
            let signInAgent = (error as? CoordinatorError)?.signInAgent
            // While a start is under way, the exit callback leaves cleanup
            // to the start. If the replacement failed, the old process may
            // also have ended, before or after the replacement was attached.
            if let previousDirectSession, let endReason = previousDirectSession.endReason {
                if self.location?.workspaceID == workspaceID, self.location?.panelID == previousDirectSession.panelID {
                    let recoveryAgent = signInAgent
                        ?? (previousDirectSession.failedForMissingSignIn ? previousDirectSession.agent : nil)
                    noteDirectSessionEnded(
                        reason: reason,
                        agent: previousDirectSession.agent,
                        signInAgent: recoveryAgent,
                        resumeAgent: previousDirectSession.agent
                    )
                }
                removeEndedDirectSession(previousDirectSession, reason: endReason)
            }
            if self.location?.workspaceID == workspaceID, failedStart == nil {
                failedStart = FailedStart(workspaceID: workspaceID, reason: reason, signInAgent: signInAgent)
            }
            ToasttyLog.warning("The coordinator's agent did not start", category: .tasks, metadata: [
                "reason": reason,
                "requested_action": replacingBusyTerminal ? "restart" : "open",
            ])
            // Keeps the installed agent that a person can choose instead.
            throw error as? CoordinatorError ?? CoordinatorError(reason)
        }
    }

    private func launchAgent(_ location: CoordinatorLocation, replacingBusyTerminal: Bool, agent: String?) async throws -> String {
        var config = try startConfiguration(agent: agent)
        guard let launcher else {
            throw CoordinatorError("The agent launcher is not available.")
        }
        // Only the agent's own profile: another profile's command can be
        // anything.
        let directAgent = AgentKind(rawValue: config.agent).flatMap { agent in
            CoordinatorDirectSessionSetting.keys(for: agent) != nil && directSessionEnabled(agent) ? agent : nil
        }
        startsDirectSession = directAgent != nil
        // `open` goes on with the conversation of a terminal agent that
        // ended by itself, or else with the saved conversation of a direct
        // session, with that agent, also when the setting names another one
        // now. `restart`, or an agent that the user chose, starts a new
        // conversation.
        var resume = directAgent != nil || replacingBusyTerminal
            ? nil
            : endedTerminalConversationToResume(location) ?? savedConversationToResumeInTerminal(location)
        if let ended = resume, config.agent != ended.agent.rawValue {
            if agent == nil {
                config = try startConfiguration(agent: ended.agent.rawValue)
            } else {
                resume = nil
            }
        }
        startsResume = resume != nil
        let directory = try preparedDirectory()
        await prepareRepository()
        // Toastty made this folder and wrote every file in it, so the agent
        // need not ask the user whether to trust it.
        await trustFolder(config.agent, directory)
        if let directAgent {
            return try await launchDirectSession(
                location,
                agent: directAgent,
                config: config,
                directory: directory,
                launcher: launcher,
                replacingBusyTerminal: replacingBusyTerminal
            )
        }
        let terminal = try terminalForStart(location, directory: directory, replacingBusyTerminal: replacingBusyTerminal)
        // What the direct session's last process left unfinished, when the
        // terminal goes on with that conversation.
        if let resume, directSession == nil, let saved = savedWorkspaceRecord?.directSession,
           saved.agentKind == resume.agent, saved.nativeSessionID == resume.nativeSessionID {
            recoverDirectTurn(resumes: true)
        }
        // The terminal holds the conversation again, as after a relaunch:
        // the launch then keeps the conversation that a paired phone knows,
        // with its settings. A launch that fails puts back what the panel
        // had before.
        let panelRecordBeforeLaunch = Self.resumeRecord(in: store.state, workspaceID: location.workspaceID, panelID: terminal.panelID)
        if let resume {
            _ = store.send(.updateTerminalPanelResumeRecord(panelID: terminal.panelID, resumeRecord: resume))
        }
        let result: AgentLaunchResult
        do {
            result = try await TaskCoordinator.launchWhenTerminalIsReady(timeout: terminalReadinessTimeout) {
                try await launcher.launchCoordinator(
                    profileID: config.agent,
                    workspaceID: location.workspaceID,
                    panelID: terminal.panelID,
                    cwd: directory,
                    // Also for a new terminal that is not the coordinator's
                    // yet, whose shell lacks it.
                    environment: CoordinatorFolder.gitEnvironment(for: folder.directoryURL),
                    model: config.model,
                    reasoningEffort: config.effort,
                    resume: resume,
                    settleFirstPromptAfterResume: resume?.agent == .claude
                )
            }
        } catch {
            if let resume, Self.resumeRecord(in: store.state, workspaceID: location.workspaceID, panelID: terminal.panelID) == resume {
                _ = store.send(.updateTerminalPanelResumeRecord(panelID: terminal.panelID, resumeRecord: panelRecordBeforeLaunch))
            }
            abandonReplacement(terminal)
            throw error
        }
        adoptReplacement(terminal, workspaceID: location.workspaceID)
        // The agent runs in the terminal now. A direct session that ran
        // before it is over, and its saved conversation is not this one.
        if let directSession { endDirectSession(directSession) }
        clearDirectSessionRecord()
        if resume == nil {
            noteStartedSession(result.sessionID)
        }
        checkInstructionsLimit(in: sessionRuntimeStore.sessionRegistry)
        ToasttyLog.info("Started the coordinator's agent", category: .tasks, metadata: [
            "session_id": result.sessionID,
            "panel_id": terminal.panelID.uuidString,
            "agent": config.agent,
            "resumed": resume == nil ? "false" : "true",
            "requested_action": replacingBusyTerminal ? "restart" : "open",
        ])
        return result.sessionID
    }

    // MARK: - The end of the agent in the coordinator's terminal

    /// Reads the session store's change before it is stored. While the
    /// agent of the coordinator's terminal runs, it keeps that agent's
    /// conversation. When the agent ends by itself, the chat keeps the
    /// conversation's rows with a notice, as for a direct session, and
    /// `open` goes on with the conversation.
    ///
    /// A direct session reports its own end (`directSessionEnded`). A
    /// start ends an agent on purpose, and a closed terminal takes the
    /// coordinator's agent with it: neither is an end by itself.
    private func noteTerminalAgentEnd(in registry: SessionRegistry) {
        guard let location, let panelID = location.panelID else {
            terminalAgent = nil
            return
        }
        if let running = registry.activeSession(for: panelID) {
            noteTerminalAgent(running, panelID: panelID, workspaceID: location.workspaceID)
            return
        }
        // The store still has the session that ends with this change.
        guard let ended = sessionRuntimeStore.sessionRegistry.activeSession(for: panelID),
              let agent = terminalAgent, agent.sessionID == ended.sessionID else { return }
        terminalAgent = nil
        guard isStarting == false,
              store.state.workspacesByID[location.workspaceID]?.panelState(for: panelID) != nil else { return }
        let conversation = agent.conversation
        let canResume = conversation.map {
            ManagedAgentResumeResolver.resumeArguments(for: $0) != nil
                && FileManager.default.fileExists(atPath: $0.sessionFilePath)
        } ?? false
        endedTerminalConversation = canResume ? conversation.map { (location, $0) } : nil
        failedStart = FailedStart(
            workspaceID: location.workspaceID,
            reason: "\(ended.agent.displayName) ended.",
            endedAgentName: ended.agent.displayName,
            canResume: canResume
        )
        ToasttyLog.warning("The coordinator's terminal agent ended", category: .tasks, metadata: [
            "session_id": ended.sessionID,
            "agent": ended.agent.rawValue,
            "can_resume": canResume ? "true" : "false",
        ])
    }

    /// The running agent, when it is no direct session, and the terminal's
    /// saved conversation. A launch drops the record of an earlier process,
    /// so a record of the running agent's kind is its conversation: the one
    /// it reported (through its hooks or its log), or the one it resumes.
    private func noteTerminalAgent(_ running: SessionRecord, panelID: UUID, workspaceID: UUID) {
        guard sessionRuntimeStore.isDirectSession(sessionID: running.sessionID) == false,
              directSession?.sessionID != running.sessionID else {
            terminalAgent = nil
            return
        }
        var conversation = terminalAgent?.sessionID == running.sessionID ? terminalAgent?.conversation : nil
        if let record = Self.resumeRecord(in: store.state, workspaceID: workspaceID, panelID: panelID),
           record.agent == running.agent {
            conversation = record
        }
        terminalAgent = (running.sessionID, conversation)
    }

    private static func resumeRecord(in state: AppState, workspaceID: UUID, panelID: UUID) -> ManagedAgentResumeRecord? {
        guard case .terminal(let terminal)? = state.workspacesByID[workspaceID]?.panelState(for: panelID) else { return nil }
        return terminal.resumeRecord
    }

    /// The ended terminal agent's conversation that `open` goes on with,
    /// while the coordinator is where it was and the transcript is there.
    private func endedTerminalConversationToResume(_ location: CoordinatorLocation) -> ManagedAgentResumeRecord? {
        guard var record = endedTerminalConversation?.record,
              endedTerminalConversation?.location.workspaceID == location.workspaceID,
              endedTerminalConversation?.location.panelID == location.panelID else { return nil }
        guard FileManager.default.fileExists(atPath: record.sessionFilePath) else {
            ToasttyLog.warning("The coordinator's ended conversation has no transcript; starting a new one", category: .tasks, metadata: [
                "transcript_path": record.sessionFilePath,
            ])
            return nil
        }
        record.scopedWorkspaceIDs = record.scopedWorkspaceIDs.map {
            $0.intersection(Set(store.state.workspacesByID.keys))
        }
        return record
    }

    /// The saved conversation that `open` goes on with in the terminal when
    /// no agent ended in this run: the panel's own, as a direct start that
    /// failed leaves it, or else the direct session's in
    /// `coordinator-workspace.json`. A direct start that failed in an
    /// older Toastty could drop the panel's record and leave only that one.
    private func savedConversationToResumeInTerminal(_ location: CoordinatorLocation) -> ManagedAgentResumeRecord? {
        guard let panelID = location.panelID else { return nil }
        var candidate: ManagedAgentResumeRecord
        if let record = Self.resumeRecord(in: store.state, workspaceID: location.workspaceID, panelID: panelID),
           CoordinatorFolder.isSameDirectory(record.cwd, folder.directoryURL) {
            candidate = record
        } else if let saved = savedWorkspaceRecord, saved.panelID == panelID, let direct = saved.directSession {
            candidate = ManagedAgentResumeRecord(
                agent: direct.agentKind,
                nativeSessionID: direct.nativeSessionID,
                sessionFilePath: direct.transcriptPath,
                cwd: folder.directoryURL.path,
                capturedAt: now(),
                scopedWorkspaceIDs: direct.scopedWorkspaceIDs
            )
        } else {
            return nil
        }
        guard FileManager.default.fileExists(atPath: candidate.sessionFilePath) else {
            ToasttyLog.warning("The coordinator's saved conversation has no transcript; starting a new one", category: .tasks, metadata: [
                "transcript_path": candidate.sessionFilePath,
            ])
            return nil
        }
        candidate.scopedWorkspaceIDs = candidate.scopedWorkspaceIDs.map {
            $0.intersection(Set(store.state.workspacesByID.keys))
        }
        return candidate
    }

    // MARK: - Direct session

    /// The coordinator's terminal starts no agent when the controller
    /// will resume its saved conversation as a direct session.
    func resumesAsDirectSession(panelID: UUID) -> Bool {
        directSessionRestoreAgent(panelID: panelID) != nil
    }

    /// The layout names the conversation to resume, including one that
    /// has only run in the terminal. The setting of that agent chooses how
    /// it resumes. A previous direct session may start over when its
    /// transcript is missing. Terminal restore handles other invalid records.
    private func directSessionRestoreAgent(panelID: UUID) -> AgentKind? {
        guard let location, location.panelID == panelID,
              let record = Self.resumeRecord(in: store.state, workspaceID: location.workspaceID, panelID: panelID),
              directSessionEnabled(record.agent),
              CoordinatorFolder.isSameDirectory(record.cwd, folder.directoryURL) else { return nil }
        if let saved = savedWorkspaceRecord, saved.panelID == panelID, let direct = saved.directSession,
           direct.agentKind == record.agent, direct.nativeSessionID == record.nativeSessionID {
            return record.agent
        }
        guard FileManager.default.fileExists(atPath: record.sessionFilePath) else { return nil }
        return record.agent
    }

    /// The conversation that `open` goes on with as a direct session: the
    /// panel's saved conversation with this agent, or else the one that
    /// this coordinator's direct session had when its process ended. `nil`
    /// when neither has a transcript to resume.
    private func directSessionToResume(
        panelID: UUID?,
        workspaceID: UUID,
        agent: AgentKind
    ) -> CoordinatorWorkspaceRecord.DirectSession? {
        var candidates: [CoordinatorWorkspaceRecord.DirectSession] = []
        if let panelID,
           case .terminal(let terminal)? = store.state.workspacesByID[workspaceID]?.panelState(for: panelID),
           let resumeRecord = terminal.resumeRecord, resumeRecord.agent == agent {
            candidates.append(.init(
                agent: agent.rawValue,
                nativeSessionID: resumeRecord.nativeSessionID,
                transcriptPath: resumeRecord.sessionFilePath,
                scopedWorkspaceIDs: resumeRecord.scopedWorkspaceIDs
            ))
        }
        if let saved = savedWorkspaceRecord, saved.panelID == panelID, let direct = saved.directSession,
           direct.agentKind == agent {
            candidates.append(direct)
        }
        guard let candidate = candidates.first else { return nil }
        guard FileManager.default.fileExists(atPath: candidate.transcriptPath) else {
            ToasttyLog.warning("The coordinator's saved conversation has no transcript; starting a new one", category: .tasks, metadata: [
                "transcript_path": candidate.transcriptPath,
            ])
            return nil
        }
        return candidate
    }

    /// Another agent started in the direct session's terminal, or its
    /// panel closed: the managed session that the process ran for is over.
    /// The process must not go on behind the new one.
    private func endDirectSessionWithoutManagedSession(in registry: SessionRegistry) {
        guard let directSession, isStarting == false,
              registry.activeSession(sessionID: directSession.sessionID) == nil else { return }
        ToasttyLog.info("Ended the direct session whose managed session is over", category: .tasks, metadata: [
            "session_id": directSession.sessionID,
        ])
        endDirectSession(directSession)
    }

    /// Starts the coordinator's agent as a process of Toastty's own. The
    /// launch plan is the one a terminal launch types, so the agent gets
    /// the same settings, hooks, skills and model. Nothing is typed.
    ///
    /// The start counts only after its checks, each before any message goes
    /// to the agent: the agent uses the user's plan sign-in, and it offers
    /// Toastty's coordinator skill when Toastty delivered it. Claude Code's
    /// start must also reach Toastty through the hooks, which report its
    /// conversation. Codex names its conversation itself. An agent that
    /// reads no sign-in or skills fails these, with the reason, in place of
    /// work billed another way.
    private func launchDirectSession(
        _ location: CoordinatorLocation,
        agent: AgentKind,
        config: TasksConfig.Coordinator,
        directory: String,
        launcher: any CoordinatorAgentLaunching,
        replacingBusyTerminal: Bool
    ) async throws -> String {
        guard let directSessionHost else {
            throw CoordinatorError("Toastty is not ready to run the coordinator without a terminal yet. Try again.")
        }
        // `open` goes on with the conversation that this coordinator's
        // direct session had, after a relaunch or after its process ended.
        // `restart` starts a new conversation.
        let resume = replacingBusyTerminal
            ? nil
            : directSessionToResume(panelID: location.panelID, workspaceID: location.workspaceID, agent: agent)
        // What the last process of the conversation left unfinished, before
        // a new process can take a message. A process that still runs
        // reports its own messages: a Restart ends it only once the new one
        // started.
        if directSession == nil {
            // Only the saved conversation goes on from its cut-off turn. A
            // start that resumes another conversation, such as the panel's
            // terminal conversation with another agent, does not.
            let saved = savedWorkspaceRecord?.directSession
            recoverDirectTurn(resumes: resume.map {
                $0.agentKind == saved?.agentKind && $0.nativeSessionID == saved?.nativeSessionID
            } ?? false)
        }
        let previous = directSession
        let terminal = try terminalForStart(location, directory: directory, replacingBusyTerminal: replacingBusyTerminal)
        // The conversation that the terminal's panel saved. A start that
        // fails stops its session, and the stop drops the panel's record:
        // the failure puts it back, so that a later start goes on with it.
        let savedConversation = savedPanelConversation(workspaceID: location.workspaceID, panelID: terminal.panelID)
        let plan: ManagedAgentLaunchPlan
        do {
            plan = try await launcher.planCoordinatorLaunch(
                profileID: config.agent,
                workspaceID: location.workspaceID,
                panelID: terminal.panelID,
                cwd: directory,
                environment: CoordinatorFolder.gitEnvironment(for: folder.directoryURL),
                model: config.model,
                reasoningEffort: config.effort,
                resumeNativeSessionID: resume?.nativeSessionID,
                scopedWorkspaceIDs: resume?.scopedWorkspaceIDs.map {
                    $0.intersection(Set(store.state.workspacesByID.keys))
                }
            )
        } catch {
            keepSavedConversation(savedConversation, workspaceID: location.workspaceID, panelID: terminal.panelID)
            abandonReplacement(terminal)
            throw error
        }
        sessionRuntimeStore.markDirectSession(sessionID: plan.sessionID)
        startingDirectSessionID = plan.sessionID
        defer {
            if startingDirectSessionID == plan.sessionID { startingDirectSessionID = nil }
        }
        // A plan for the same panel ended the session of the process that
        // ran there.
        if let previous, previous.panelID == terminal.panelID {
            endDirectSession(previous)
        }

        var session: AgentDirectSession?
        do {
            let skills = plan.environment[ToasttyLaunchContextEnvironment.skillsRootKey] == nil
                ? []
                : Self.coordinatorSkillCommands
            let driver: any DirectSessionDriver
            let launch: AgentProcessLaunch
            switch agent {
            case .codex:
                let terminalEnvironment = terminalEnvironment(terminal.panelID)
                let made = try CodexAppServerLaunch.make(
                    plannedArguments: plan.argv,
                    managedProfile: (
                        CodexSkillsContract.profileName,
                        CodexManagedProfileConfig.enabledPluginSelectors(
                            codexHome: plan.environment["CODEX_HOME"] ?? terminalEnvironment["CODEX_HOME"]
                                ?? ProcessInfo.processInfo.environment["CODEX_HOME"]
                        )
                    ),
                    baseEnvironment: ProcessInfo.processInfo.environment,
                    terminalEnvironment: terminalEnvironment,
                    plannedEnvironment: plan.environment,
                    directory: directory
                )
                launch = made.launch
                driver = CodexAppServerSession(
                    requirements: .init(requiresPlanSignIn: true, anyOfSkills: skills),
                    settings: made.settings,
                    clientVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"
                )
            default:
                launch = try ClaudeStreamLaunch.make(
                    plannedArguments: plan.argv,
                    resumeNativeSessionID: resume?.nativeSessionID,
                    baseEnvironment: ProcessInfo.processInfo.environment,
                    terminalEnvironment: terminalEnvironment(terminal.panelID),
                    plannedEnvironment: plan.environment,
                    directory: directory
                )
                driver = ClaudeStreamSession(
                    requirements: .init(requiresPlanSignIn: true, anyOfCommands: skills),
                    at: now()
                )
            }
            let started = AgentDirectSession(
                panelID: terminal.panelID,
                sessionID: plan.sessionID,
                agent: agent,
                driver: driver,
                host: directSessionHost,
                now: now,
                onConversation: { [weak self] conversation in
                    self?.noteDirectConversation(conversation, sessionID: plan.sessionID, directory: directory)
                },
                onTurnStart: { [weak self] in
                    guard let self else { return }
                    self.sessionRuntimeStore.noteDirectSessionTurnStarted(sessionID: plan.sessionID, at: self.now())
                },
                onTurnEnd: { [weak self] end in self?.noteDirectTurnEnd(end, sessionID: plan.sessionID) },
                onWaitingRequestChange: { [weak self] waiting in
                    guard let self else { return }
                    self.sessionRuntimeStore.noteDirectSessionWaitingRequest(
                        sessionID: plan.sessionID,
                        waiting: waiting.map {
                            SessionRuntimeStore.directSessionWaitingStatus(
                                permissionSummary: $0.permissionSummary,
                                agentName: agent.displayName
                            )
                        },
                        at: self.now()
                    )
                },
                onMessagesInTurnChange: { [weak self] messages in
                    self?.noteDirectMessagesInTurn(messages, sessionID: plan.sessionID)
                },
                onPartialTextChange: { [weak self] partial in
                    self?.chat?.noteDirectSessionPartialText(partial, panelID: terminal.panelID)
                },
                onEnd: { [weak self] reason in self?.directSessionEnded(sessionID: plan.sessionID, reason: reason) }
            )
            session = started
            directSessionHost.attachDirectSession(started)
            try started.start(launch: launch)
            try await waitForDirectSessionStart(started)
            // The previous process owns its turn and recovery state until
            // the replacement has passed every check.
            directMessagesInTurn = []
            if resume == nil { cutOffMessage = nil }
            directSession = started
            started.admit()
        } catch {
            if let session {
                session.stop()
                directSessionHost.detachDirectSession(session)
            }
            sessionRuntimeStore.stopSession(sessionID: plan.sessionID, at: now())
            keepSavedConversation(savedConversation, workspaceID: location.workspaceID, panelID: terminal.panelID)
            abandonReplacement(terminal)
            throw error as? CoordinatorError ?? CoordinatorError(
                "The coordinator's agent did not start: \(error.localizedDescription)"
            )
        }
        adoptReplacement(terminal, workspaceID: location.workspaceID)
        // The other terminal's process, when Restart moved the coordinator.
        if let previous, previous.panelID != terminal.panelID {
            endDirectSession(previous)
        }
        if resume == nil {
            noteStartedSession(plan.sessionID)
        }
        saveDirectSessionRecord(sessionID: plan.sessionID)
        ToasttyLog.info("Started the coordinator's agent as a direct session", category: .tasks, metadata: [
            "session_id": plan.sessionID,
            "agent": agent.rawValue,
            "panel_id": terminal.panelID.uuidString,
            "resumed": resume == nil ? "false" : "true",
            "native_session_id": sessionRuntimeStore.nativeSessionBindingConfirmation(for: plan.sessionID)?.nativeSessionID ?? "none",
            "plan": session?.startDetails["plan"] ?? "none",
            "requested_action": replacingBusyTerminal ? "restart" : "open",
        ])
        return plan.sessionID
    }

    /// The conversation that the coordinator's terminal panel saved: its
    /// resume record, and the ID that a paired device knows it by.
    struct SavedPanelConversation: Equatable {
        var resumeRecord: ManagedAgentResumeRecord
        var remoteConversationID: RemoteConversationID?
    }

    private func savedPanelConversation(workspaceID: UUID, panelID: UUID) -> SavedPanelConversation? {
        guard case .terminal(let terminal)? = store.state.workspacesByID[workspaceID]?.panelState(for: panelID),
              let record = terminal.resumeRecord else { return nil }
        return SavedPanelConversation(resumeRecord: record, remoteConversationID: terminal.remoteConversationID)
    }

    /// Puts back the conversation that the panel saved, after a direct
    /// start that failed or a sign-in command: the start's plan and the
    /// stop of its session, or the end of a command in the terminal, drop
    /// or replace the panel's record. An agent that runs in the panel now
    /// owns the record, and keeps it.
    private func keepSavedConversation(_ saved: SavedPanelConversation?, workspaceID: UUID, panelID: UUID) {
        guard let saved, sessionRuntimeStore.sessionRegistry.activeSession(for: panelID) == nil,
              case .terminal(let terminal)? = store.state.workspacesByID[workspaceID]?.panelState(for: panelID)
        else { return }
        var restored = false
        if terminal.resumeRecord != saved.resumeRecord {
            restored = store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: saved.resumeRecord))
        }
        if terminal.remoteConversationID == nil, let remoteConversationID = saved.remoteConversationID {
            restored = store.send(.updateTerminalPanelRemoteConversationID(
                panelID: panelID, remoteConversationID: remoteConversationID
            )) || restored
        }
        guard restored else { return }
        ToasttyLog.info("Put back the coordinator's saved conversation", category: .tasks, metadata: [
            "panel_id": panelID.uuidString,
            "agent": saved.resumeRecord.agent.rawValue,
            "native_session_id": saved.resumeRecord.nativeSessionID,
        ])
    }

    /// The agent's process named its conversation: its own ID of it, and
    /// the file that holds its history. Claude Code's hooks report the same
    /// when it starts. Codex's hook reports it with the first turn only, so
    /// a resumed conversation would show no history until a message.
    private func noteDirectConversation(_ conversation: DirectSessionConversation, sessionID: String, directory: String) {
        guard let record = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID),
              directSession?.sessionID == sessionID || startingDirectSessionID == sessionID else { return }
        var resumeRecord = ManagedAgentResumeRecord(
            agent: record.agent,
            nativeSessionID: conversation.nativeSessionID,
            sessionFilePath: conversation.transcriptPath,
            cwd: directory,
            capturedAt: now()
        )
        resumeRecord.scopedWorkspaceIDs = record.scopedWorkspaceIDs
        guard sessionRuntimeStore.confirmNativeSessionBinding(
            managedSessionID: sessionID,
            panelID: record.panelID,
            record: resumeRecord
        ) else { return }
        // The process named the conversation, so nobody has to look for
        // its file.
        (launcher as? AgentLaunchService)?.cancelNativeSessionObservation(sessionID: sessionID)
        _ = store.send(.updateTerminalPanelResumeRecord(panelID: record.panelID, resumeRecord: resumeRecord))
    }

    /// The names under which an agent offers Toastty's coordinator skill:
    /// from the plugin that Toastty delivers, or from the folder.
    static let coordinatorSkillCommands = ["toastty:toastty-coordinator", "toastty-coordinator"]

    /// Waits until the process answered the start requests and the checks
    /// of its account and skills passed, and then until Toastty knows its
    /// conversation: from Claude Code's hooks, or from Codex's own answer.
    private func waitForDirectSessionStart(_ session: AgentDirectSession) async throws {
        let deadline = ContinuousClock.now + directSessionStartTimeout
        while true {
            if let reason = session.endReason {
                throw CoordinatorError(reason, signInAgent: session.failedForMissingSignIn ? session.agent : nil)
            }
            guard startingDirectSessionID == session.sessionID,
                  sessionRuntimeStore.sessionRegistry.activeSession(sessionID: session.sessionID) != nil else {
                throw CoordinatorError("The coordinator's agent ended while it started.")
            }
            switch session.phase {
            case .failed(let reason):
                throw CoordinatorError(reason, signInAgent: session.failedForMissingSignIn ? session.agent : nil)
            case .ready where (session.agent != .claude
                               || sessionRuntimeStore.hasStartReportFromHook(sessionID: session.sessionID))
                && sessionRuntimeStore.nativeSessionBindingConfirmation(for: session.sessionID) != nil:
                return
            case .ready, .starting:
                break
            }
            guard ContinuousClock.now < deadline else {
                if session.phase == .ready, session.agent == .claude {
                    throw CoordinatorError(
                        "Claude Code ran without Toastty's hooks: its start did not reach Toastty. "
                            + "Toastty sent it no message. Without the hooks the coordinator has no status and no saved conversation."
                    )
                }
                if session.phase == .ready {
                    throw CoordinatorError(
                        "Toastty could not take \(session.agent.displayName)'s conversation as the coordinator's. "
                            + "Toastty sent it no message."
                    )
                }
                throw CoordinatorError("\(session.agent.displayName) did not answer Toastty's start request in time.")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Saves the agent's ID of the direct session's conversation and its
    /// transcript file, as the session store has them.
    private func saveDirectSessionRecord(sessionID: String) {
        guard let workspaceFileURL, let location,
              let confirmation = sessionRuntimeStore.nativeSessionBindingConfirmation(for: sessionID),
              confirmation.panelID == location.panelID else { return }
        let record = CoordinatorWorkspaceRecord(
            workspaceID: location.workspaceID,
            panelID: location.panelID,
            directSession: .init(
                agent: confirmation.agent.rawValue,
                nativeSessionID: confirmation.nativeSessionID,
                transcriptPath: confirmation.sessionFilePath,
                scopedWorkspaceIDs: sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID)?.scopedWorkspaceIDs,
                messagesInTurn: messagesInTurnToSave,
                cutOffMessage: cutOffMessage
            )
        )
        guard record != savedWorkspaceRecord else { return }
        do {
            try record.save(to: workspaceFileURL)
            savedWorkspaceRecord = record
        } catch {
            ToasttyLog.warning("Could not save the coordinator's direct session", category: .tasks, metadata: [
                "path": workspaceFileURL.path, "error": error.localizedDescription,
            ])
        }
    }

    private func clearDirectSessionRecord() {
        // The terminal's agent goes on with its own conversation.
        directMessagesInTurn = []
        cutOffMessage = nil
        guard savedWorkspaceRecord?.directSession != nil else { return }
        savedWorkspaceRecord?.directSession = nil
        guard let workspaceFileURL, let record = savedWorkspaceRecord else { return }
        do {
            try record.save(to: workspaceFileURL)
        } catch {
            ToasttyLog.warning("Could not save where the coordinator lives", category: .tasks, metadata: [
                "path": workspaceFileURL.path, "error": error.localizedDescription,
            ])
        }
    }

    /// Stops a direct session's process and takes it out of the
    /// conversation. Its managed session is ended by whoever replaced it.
    private func endDirectSession(_ session: AgentDirectSession) {
        session.stop()
        directSessionHost?.detachDirectSession(session)
        if directSession === session { directSession = nil }
    }

    /// The direct session's process ended by itself, or its checks failed
    /// after the start. The conversation stays saved: Open goes on with it.
    private func directSessionEnded(sessionID: String, reason: String) {
        guard let session = directSession, session.sessionID == sessionID else { return }
        // A replacement in progress settles this exit when its own
        // start succeeds or fails.
        guard isStarting == false else { return }
        // Before the session leaves the conversation list, so that the
        // chat keeps its rows when it reads the change.
        noteDirectSessionEnded(reason: reason, agent: session.agent, signInAgent: session.failedForMissingSignIn ? session.agent : nil)
        removeEndedDirectSession(session, reason: reason)
        drain()
    }

    private func removeEndedDirectSession(_ session: AgentDirectSession, reason: String) {
        if directSession === session { directSession = nil }
        directSessionHost?.detachDirectSession(session)
        sessionRuntimeStore.stopSession(sessionID: session.sessionID, at: now())
        ToasttyLog.warning("The coordinator's direct session ended", category: .tasks, metadata: [
            "session_id": session.sessionID,
            "reason": reason,
            "can_resume": failedStart?.canResume == true ? "true" : "false",
        ])
    }

    private func noteDirectSessionEnded(reason: String, agent: AgentKind, signInAgent: AgentKind?, resumeAgent: AgentKind? = nil) {
        // The session's end is the direct session's, not a terminal agent's.
        terminalAgent = nil
        guard let location else { return }
        failedStart = FailedStart(
            workspaceID: location.workspaceID,
            reason: reason,
            signInAgent: signInAgent,
            endedAgentName: agent.displayName,
            canResume: directSessionToResume(
                panelID: location.panelID, workspaceID: location.workspaceID, agent: agent
            ) != nil,
            resumeAgent: resumeAgent
        )
    }

    /// The end of one turn of the direct session, as the agent's process
    /// reported it. The turn names the messages that it answered, so the
    /// message that started it is known exactly.
    private func noteDirectTurnEnd(_ end: DirectSessionTurnEnd, sessionID: String) {
        guard directSession?.sessionID == sessionID else { return }
        if end.interrupted {
            sessionRuntimeStore.noteDirectSessionTurnInterrupted(sessionID: sessionID, at: now())
        } else {
            sessionRuntimeStore.noteDirectSessionTurnEnded(
                sessionID: sessionID,
                failed: end.failed,
                detail: end.failed ? end.errorMessage : end.lastMessage,
                at: now()
            )
        }
        if let failure = end.claudeFailure {
            var metadata = ["session_id": sessionID, "failure": failure.kind]
            switch failure {
            case .accessDenied(let status), .transient(.some(let status)):
                metadata["http_status"] = String(status)
            case .quotaExhausted(.some(let resetsAt)):
                metadata["resets_at"] = resetsAt.ISO8601Format()
            default:
                break
            }
            ToasttyLog.info("Claude reported a failed coordinator turn", category: .tasks, metadata: metadata)
        }
        saveDirectSessionRecord(sessionID: sessionID)
        let answered = Set(end.clientRequestIDs)
        let startedByKey = promptsAwaitingTurnEnd.last {
            $0.sessionID == sessionID && answered.contains($0.messageID)
        }?.key
        promptsAwaitingTurnEnd.removeAll {
            $0.sessionID == sessionID && answered.contains($0.messageID)
        }
        onTurnEnd?(TurnEnd(sessionID: sessionID, failed: end.failed, startedByKey: startedByKey))
    }

    // MARK: - A turn that a quit cut off

    /// The direct session's messages whose turn has not ended changed:
    /// saved before the line of a new one is written, so that a quit in
    /// any moment after leaves a record of it.
    private func noteDirectMessagesInTurn(_ messages: [AgentDirectSession.MessageInTurn], sessionID: String) {
        guard directSession?.sessionID == sessionID else { return }
        let known = Dictionary(directMessagesInTurn.map { ($0.messageID, $0) }, uniquingKeysWith: { first, _ in first })
        directMessagesInTurn = messages.map { message in
            if let saved = known[message.messageID] { return saved }
            // This controller's own entry, or else a paired phone's message.
            let entry = directSendInProgress?.id == message.clientRequestID ? directSendInProgress : nil
            return CoordinatorWorkspaceRecord.UnfinishedMessage(
                id: message.clientRequestID,
                messageID: message.messageID,
                text: message.text,
                byUser: entry?.byUser ?? true,
                attachmentFolders: entry?.attachmentFolders,
                originalID: entry?.originalID
            )
        }
        saveDirectSessionTurnState()
    }

    /// What the record of the direct session lists as `messagesInTurn`. A
    /// message of `recoveredMessagesNotSaved` is in it while its recovered
    /// entry waits and is not being sent, or while the queue file lists the
    /// entry that the recovery replaced or removed.
    private var messagesInTurnToSave: [CoordinatorWorkspaceRecord.UnfinishedMessage]? {
        let waiting = Set((queuedEntries + pausedEntries).map(\.id)).subtracting(directMessagesInTurn.map(\.id))
        let messages = recoveredMessagesNotSaved.filter {
            waiting.contains(Self.recoveredID(of: $0)) || savedEntryIDs.contains($0.id)
        } + directMessagesInTurn
        return messages.isEmpty ? nil : messages
    }

    /// Writes `messagesInTurnToSave` and `cutOffMessage` into the saved
    /// record of the direct session, when there is one.
    private func saveDirectSessionTurnState() {
        guard let workspaceFileURL, var record = savedWorkspaceRecord, record.directSession != nil else { return }
        record.directSession?.messagesInTurn = messagesInTurnToSave
        record.directSession?.cutOffMessage = cutOffMessage
        guard record != savedWorkspaceRecord else { return }
        do {
            try record.save(to: workspaceFileURL)
            savedWorkspaceRecord = record
        } catch {
            ToasttyLog.warning("Could not save the direct session's unfinished turn", category: .tasks, metadata: [
                "path": workspaceFileURL.path, "error": error.localizedDescription,
            ])
        }
    }

    /// Before a new process of the direct session's conversation starts:
    /// reads the messages that the last process got and whose turn did not
    /// end against the agent's transcript (`DirectTurnRecovery`).
    ///
    /// - A message that the agent took had its turn cut off. When the start
    ///   goes on with the same conversation, the chat says so
    ///   (`cutOffMessage`), and the user can send it again.
    /// - A message that Claude never took waits with the paused entries,
    ///   marked as such, until the user sends it, edits it or removes it.
    ///   Nothing is sent again without the user.
    /// - When the transcript cannot be read, or Codex's transcript does not
    ///   show the message, such a message waits as one whose typing a quit
    ///   interrupted: the coordinator may have it.
    private func recoverDirectTurn(resumes: Bool) {
        let messages = directMessagesInTurn
        // A new conversation does not go on from the old one's turn.
        if resumes == false { cutOffMessage = nil }
        guard messages.isEmpty == false else {
            saveDirectSessionTurnState()
            return
        }
        directMessagesInTurn = []
        let outcome = savedWorkspaceRecord?.directSession.map {
            DirectTurnRecovery.resolve(messages, transcriptPath: $0.transcriptPath, agent: $0.agentKind)
        } ?? DirectTurnRecovery.Outcome(unknown: messages)
        if resumes, let first = outcome.taken.first {
            cutOffMessage = first
        }
        var paused = pausedEntries
        // A taken message is in the conversation: it does not wait as an
        // interrupted one.
        // Nor as the saved copy of a paired device's message, which the
        // conversation's queue had not yet reported as given to the process.
        paused.removeAll { entry in outcome.taken.contains { Self.isPausedCopy(entry, of: $0) } }
        // In the order they were sent, before the entries that waited. Each
        // gets a new ID: the conversation refuses an ID that it took in this
        // run as a duplicate, and the process can end without a quit. The ID
        // comes from the message's line, so a recovery that a second quit
        // interrupts finds its copy and makes no other. The entry keeps the
        // folders of its files.
        var front: [QueuedEntry] = []
        for message in outcome.notTaken + outcome.unknown {
            let recoveredID = Self.recoveredID(of: message)
            // Recovered before a second quit, or never typed at all.
            guard (queuedEntries + paused).contains(where: { $0.id == recoveredID }) == false,
                  queuedEntries.contains(where: { $0.id == message.id }) == false else { continue }
            let notTaken = outcome.notTaken.contains(message)
            let earlier = paused.firstIndex(where: { Self.isPausedCopy($0, of: message) }).map { paused.remove(at: $0) }
            front.append(QueuedEntry(
                id: recoveredID,
                // The text names the files in the folders that the entry
                // owns: for a device's message, the copies and not the
                // uploads.
                text: earlier?.text ?? message.text,
                byUser: message.byUser,
                typingWasInterrupted: notTaken == false,
                quitBeforeTaken: notTaken,
                attachmentFolders: earlier?.attachmentFolders ?? message.attachmentFolders ?? [],
                // A phone that sent it knows it by this ID, also after a
                // second recovery.
                originalID: message.originalID ?? message.id
            ))
        }
        paused.insert(contentsOf: front, at: 0)
        if paused != pausedEntries {
            pausedEntries = paused
            heldSetToken = UUID().uuidString
            queuedCount = queuedEntries.count + pausedEntries.count
            // Until the queue file holds the copies, the record keeps the
            // messages: the next start finds them again.
            if saveQueue() == false { recoveredMessagesNotSaved += messages }
        }
        saveDirectSessionTurnState()
        ToasttyLog.info("Read the direct session's unfinished turn against its transcript", category: .tasks, metadata: [
            "taken": String(outcome.taken.count),
            "not_taken": String(outcome.notTaken.count),
            "unknown": String(outcome.unknown.count),
            "resumes": resumes ? "true" : "false",
        ])
    }

    /// The ID of the queue's entry for a message that a recovery put there.
    private static func recoveredID(of message: CoordinatorWorkspaceRecord.UnfinishedMessage) -> String {
        "recovered-\(message.messageID)"
    }

    /// The ID of the queue's entry for a cut-off message that the user sends
    /// again.
    private static func sentAgainID(of message: CoordinatorWorkspaceRecord.UnfinishedMessage) -> String {
        "again-\(message.messageID)"
    }

    /// Whether the paused `entry` is the same message as `message`, which
    /// the direct session's process got before a quit. The ID alone does not
    /// say so: a paired device chooses the ID of its message, and it can be
    /// the ID of another message that waits here.
    private static func isPausedCopy(
        _ entry: QueuedEntry,
        of message: CoordinatorWorkspaceRecord.UnfinishedMessage
    ) -> Bool {
        guard entry.id == message.id else { return false }
        // Sent from this queue: the quit interrupted its typing.
        if message.attachmentFolders != nil { return entry.typingWasInterrupted }
        // Sent by a device: its entry is marked as not sent under the
        // device's own ID (`heldEntry`). A recovered entry has another ID.
        return entry.quitBeforeTaken && entry.originalID == nil
    }

    /// Sends the message whose turn a quit cut off again, as a new message:
    /// at the open prompt, or queued behind what waits. The new message owns
    /// no folder of attached files: the conversation has the first one, which
    /// names the files, so Remove on the new one must not delete them.
    func sendCutOffMessageAgain() throws {
        guard let message = cutOffMessage else {
            throw CoordinatorError("There is no message to send again.")
        }
        // The save of a message that is sent at once writes the notice away
        // with it. One that waits is saved before the notice is: its ID says
        // after a quit that it was sent again.
        cutOffMessage = nil
        do {
            try send(message.text, byUser: message.byUser, id: Self.sentAgainID(of: message))
        } catch {
            cutOffMessage = message
            throw error
        }
        saveDirectSessionTurnState()
    }

    /// The chat stops saying that the turn was cut off.
    func dismissCutOffMessage() {
        guard cutOffMessage != nil else { return }
        cutOffMessage = nil
        saveDirectSessionTurnState()
    }

    /// After a relaunch, goes on with the saved conversation as a direct
    /// session. The terminal starts no agent for it (`resumesAsDirectSession`).
    private func resumeDirectSessionAfterRelaunch() {
        guard directSessionHost != nil, let panelID = location?.panelID else { return }
        Task { @MainActor [weak self] in
            guard let self, let location = self.location, location.panelID == panelID,
                  self.directSessionHost != nil, self.directSession == nil, self.session == nil,
                  self.isStarting == false, self.failedStart == nil,
                  let agent = self.directSessionRestoreAgent(panelID: panelID) else { return }
            _ = try? await self.startAgent(location, replacingBusyTerminal: false, agent: agent.rawValue)
        }
    }

    // MARK: - Work handed to the coordinator's terminal

    /// How often the wait for the sign-in command looks at the terminal.
    static let signInPollInterval: Duration = .milliseconds(250)
    /// A command that the shell reports as running within this time has
    /// started. One that never shows as running, such as a command that is
    /// not found, counts as ended after it.
    static let signInCommandStartGrace: Duration = .seconds(3)
    /// The wait for the sign-in command gives up after this time. The
    /// notice then offers Sign In and Restart Coordinator again.
    static let signInTimeout: Duration = .seconds(900)
    /// How long the direct session's process may take to end before its
    /// conversation moves to the terminal.
    static let directSessionEndTimeout: Duration = .seconds(5)

    /// The coordinator's terminal, when its shell can take a command now:
    /// the sign-in command, or the launch that moves the conversation
    /// there. The terminal of a direct session is a plain shell, and the
    /// user can run anything in it: a command typed while a program runs
    /// there would go to that program. A busy terminal shows, so that the
    /// user can end its command: the header of a direct session's chat has
    /// no Terminal button.
    private func terminalForHandoff() throws -> (location: CoordinatorLocation, panelID: UUID) {
        guard let location, let panelID = location.panelID else {
            throw CoordinatorError("The coordinator has no terminal. Restart Coordinator opens one.")
        }
        guard managedAgentRestoreState(panelID) == .inactive, promptState(panelID) == .idleAtPrompt else {
            // As after a handoff that works, also from the dock.
            openFullView(showingTerminal: true)
            throw CoordinatorError(Self.busyTerminalReason)
        }
        return (location, panelID)
    }

    static let busyTerminalReason = "The coordinator's terminal is busy or not ready. "
        + "End the command that runs there, and try again."

    private static func handoffFailureReason(for error: any Error) -> String {
        if let error = error as? CoordinatorError {
            return error.message
        }
        switch error as? AgentLaunchError {
        case .panelBusy, .terminalUnavailable:
            return busyTerminalReason
        case .commandDeliveryUncertain:
            return "The command may not have reached the terminal. Check the coordinator's terminal."
        default:
            return error.localizedDescription
        }
    }

    /// Sign In, on the notice of a start that failed, or of an agent that
    /// ended, because the agent has no plan sign-in: Claude Code's Claude
    /// plan or Codex's ChatGPT plan. A direct session cannot sign in, so
    /// the sign-in runs in the coordinator's terminal, which is a plain
    /// shell: Toastty types the agent's sign-in command there and shows the
    /// terminal. The user finishes the sign-in in the browser.
    ///
    /// When the command ends, Toastty starts the agent again by itself, as
    /// Open does, so a saved conversation goes on. The start checks run
    /// before any message goes to the agent. A start after a sign-in that
    /// the user gave up therefore costs nothing: it fails with the same
    /// reason, and the notice shows again.
    func signIn() throws {
        guard isStarting == false, session == nil else {
            throw CoordinatorError("The coordinator's agent runs or starts already.")
        }
        // The agent whose start failed, also when tasks.toml names another
        // agent and the user chose this one in its place.
        guard let agent = startFailureSignInAgent else {
            throw CoordinatorError("The coordinator's agent does not wait for a sign-in.")
        }
        let config = try startConfiguration(agent: agent.rawValue)
        guard let launcher else {
            throw CoordinatorError("The agent launcher is not available.")
        }
        let terminal = try terminalForHandoff()
        // The end of the sign-in command drops the panel's saved
        // conversation, as the end of any command there does. The start
        // after it goes on with that conversation.
        let savedConversation = savedPanelConversation(
            workspaceID: terminal.location.workspaceID, panelID: terminal.panelID
        )
        do {
            try launcher.typeSignInCommand(profileID: config.agent, panelID: terminal.panelID)
        } catch {
            throw CoordinatorError(Self.handoffFailureReason(for: error))
        }
        ToasttyLog.info("Typed the sign-in command into the coordinator's terminal", category: .tasks, metadata: [
            "panel_id": terminal.panelID.uuidString,
            "agent": agent.rawValue,
        ])
        openFullView(showingTerminal: true)
        startWhenSignInEnds(
            location: terminal.location,
            panelID: terminal.panelID,
            agent: agent,
            savedConversation: savedConversation
        )
    }

    private func startWhenSignInEnds(
        location: CoordinatorLocation,
        panelID: UUID,
        agent: AgentKind,
        savedConversation: SavedPanelConversation?
    ) {
        signInWatch?.cancel()
        let startCount = startCount
        let watchID = UUID()
        signInWatchID = watchID
        signInWatch = Task { @MainActor [weak self] in
            let clock = ContinuousClock()
            let typedAt = clock.now
            var commandRan = false
            var ended = false
            while ended == false {
                do {
                    try await Task.sleep(for: Self.signInPollInterval)
                } catch {
                    return
                }
                // Another start, an agent in the terminal or another
                // coordinator ends the wait.
                guard let self, self.signInWatchID == watchID else { return }
                guard self.startCount == startCount, self.session == nil,
                      self.location?.workspaceID == location.workspaceID, self.location?.panelID == panelID,
                      clock.now - typedAt < Self.signInTimeout else {
                    self.signInWatch = nil
                    return
                }
                switch self.promptState(panelID) {
                case .busy:
                    commandRan = true
                case .idleAtPrompt:
                    ended = commandRan || clock.now - typedAt >= Self.signInCommandStartGrace
                case .exited, .unavailable:
                    break
                }
            }
            guard let self, self.signInWatchID == watchID else { return }
            self.signInWatch = nil
            guard let location = self.location, location.panelID == panelID else { return }
            self.keepSavedConversation(savedConversation, workspaceID: location.workspaceID, panelID: panelID)
            ToasttyLog.info("The sign-in command ended; starting the coordinator's agent", category: .tasks)
            guard (try? await self.startAgent(
                location, replacingBusyTerminal: false, agent: agent.rawValue
            )) != nil else { return }
            // The sign-in showed the terminal. The agent does not run
            // there, so the chat shows again.
            if self.directSession != nil, self.location?.panelID == panelID {
                self.showsTerminal = false
            }
        }
    }

    /// Whether the header of the coordinator's panel has the switch between
    /// the chat and the terminal. While the terminal shows, it always has
    /// it, as Chat: it is the way back. While the chat shows, it has no
    /// Terminal for a direct session that runs or starts: its terminal is a
    /// plain shell, and Sign In and Continue in Terminal show the terminal
    /// themselves.
    var panelHeaderOffersModeToggle: Bool {
        showsTerminal || status?.agentIsDirectSession != true
    }

    /// The coordinator's agent is a direct session that runs: Continue in
    /// Terminal applies.
    var offersContinueInTerminal: Bool {
        guard let directSession, directSession.agent == .claude, isStarting == false else { return false }
        return session?.sessionID == directSession.sessionID
    }

    /// Continue in Terminal: ends the Claude Code direct session's process and goes on
    /// with the same conversation in a Claude Code in the coordinator's
    /// terminal, where the user can use what a direct session refuses,
    /// such as `/login` and `/permissions`. The setting does not change.
    ///
    /// - It is refused while a turn runs, a request waits or a message is
    ///   on its way to the agent. The end of the process would cut that
    ///   work off, and a message that the process holds is in no
    ///   transcript. The user stops the turn or waits for its end.
    /// - Messages that wait in the queue stay there. They go to the Claude
    ///   Code in the terminal when its prompt opens, in order.
    /// - The saved record of the direct session stays. With the setting
    ///   still on, the next launch of Toastty goes on with the same
    ///   conversation as a direct session (`resumesAsDirectSession`), and
    ///   so does Open after the Claude Code in the terminal ended. Restart
    ///   starts a new conversation as a direct session.
    func continueInTerminal() async throws {
        guard isStarting == false else {
            throw CoordinatorError("The coordinator is starting. Try again when it runs.")
        }
        guard let direct = directSession, session?.sessionID == direct.sessionID else {
            throw CoordinatorError("The coordinator's agent runs in its terminal already, or does not run.")
        }
        // The move is Claude Code's: its sign-in and its commands that a
        // direct session refuses are the reason for it.
        guard direct.agent == .claude else {
            throw CoordinatorError("Continue in Terminal is for Claude Code only.")
        }
        let moment = now()
        let promptIsOpen: Bool
        if let summary = syncConversationSubscription()?.snapshot(at: moment)?.summary {
            if case .openPrompt = summary.inputAvailability { promptIsOpen = true } else { promptIsOpen = false }
        } else {
            promptIsOpen = true
        }
        guard direct.isAtOpenPrompt, promptIsOpen else {
            throw CoordinatorError(
                "The coordinator works on a turn or waits for an answer. Stop the turn, or wait for its end, "
                    + "then choose Continue in Terminal again."
            )
        }
        // The agent that runs is Claude, also when tasks.toml names another.
        let config = try startConfiguration(agent: AgentKind.claude.rawValue)
        guard let launcher else {
            throw CoordinatorError("The agent launcher is not available.")
        }
        let terminal = try terminalForHandoff()
        let directory = try preparedDirectory()
        guard let binding = sessionRuntimeStore.nativeSessionBindingConfirmation(for: direct.sessionID),
              binding.panelID == terminal.panelID,
              FileManager.default.fileExists(atPath: binding.sessionFilePath) else {
            throw CoordinatorError(
                "The coordinator's conversation has no message yet, so there is nothing to continue. Send a message first."
            )
        }
        let scopedWorkspaceIDs = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: direct.sessionID)?
            .scopedWorkspaceIDs.map { $0.intersection(Set(store.state.workspacesByID.keys)) }
        // The next launch finds the conversation as it is now.
        saveDirectSessionRecord(sessionID: direct.sessionID)

        let workspaceID = terminal.location.workspaceID
        startingWorkspaceID = workspaceID
        failedStart = nil
        startCount += 1
        defer {
            if startingWorkspaceID == workspaceID { startingWorkspaceID = nil }
            drain()
        }
        // From here no sender reaches the process, and it ends: at its
        // open prompt Claude Code ends when its input closes.
        endDirectSession(direct)
        do {
            // Two processes must not write one transcript. A process that
            // stays after its input closed and after SIGTERM is killed.
            var deadline = ContinuousClock.now + Self.directSessionEndTimeout
            var killed = false
            while direct.processIsRunning {
                if ContinuousClock.now >= deadline {
                    guard killed == false else {
                        throw CoordinatorError("The coordinator's Claude Code process did not end.")
                    }
                    direct.killProcess()
                    killed = true
                    deadline = ContinuousClock.now + .seconds(2)
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            let result = try await launcher.launchCoordinator(
                profileID: config.agent,
                workspaceID: workspaceID,
                panelID: terminal.panelID,
                cwd: directory,
                environment: CoordinatorFolder.gitEnvironment(for: folder.directoryURL),
                model: config.model,
                reasoningEffort: config.effort,
                resume: ManagedAgentResumeRecord(
                    agent: .claude,
                    nativeSessionID: binding.nativeSessionID,
                    sessionFilePath: binding.sessionFilePath,
                    cwd: directory,
                    capturedAt: now(),
                    scopedWorkspaceIDs: scopedWorkspaceIDs
                ),
                settleFirstPromptAfterResume: false
            )
            ToasttyLog.info("Moved the coordinator's direct session to its terminal", category: .tasks, metadata: [
                "session_id": result.sessionID,
                "ended_session_id": direct.sessionID,
                "panel_id": terminal.panelID.uuidString,
                "native_session_id": binding.nativeSessionID,
            ])
        } catch {
            // The managed session of the process that ended is over too.
            sessionRuntimeStore.stopSession(sessionID: direct.sessionID, at: now())
            let reason = "The conversation did not move to the terminal: \(Self.handoffFailureReason(for: error)) "
                + "Open Coordinator goes on with it without a terminal."
            if location?.workspaceID == workspaceID {
                failedStart = FailedStart(workspaceID: workspaceID, reason: reason)
            }
            ToasttyLog.warning("Could not move the coordinator's direct session to its terminal", category: .tasks, metadata: [
                "reason": reason,
            ])
            throw CoordinatorError(reason)
        }
        openFullView(showingTerminal: true)
    }

    /// The terminal the agent starts in: the coordinator's own when it can
    /// take a command, else a new one in the same workspace. A new terminal
    /// that replaces one becomes the coordinator's only after the agent
    /// started in it, so a start that fails ends no running agent.
    private func terminalForStart(
        _ location: CoordinatorLocation,
        directory: String,
        replacingBusyTerminal: Bool
    ) throws -> StartTerminal {
        if let panelID = location.panelID {
            let isBusy = sessionRuntimeStore.sessionRegistry.activeSession(for: panelID) != nil
                || promptState(panelID) == .busy
                || promptState(panelID) == .exited
                // Closing the terminal also drops its pending resume or any
                // text that may have been left there by an unconfirmed paste.
                || managedAgentRestoreState(panelID) != .inactive
            if replacingBusyTerminal == false || isBusy == false {
                return StartTerminal(panelID: panelID, tabID: nil, replacedPanelID: nil)
            }
        }
        let terminal = StartTerminal(panelID: UUID(), tabID: UUID(), replacedPanelID: location.panelID)
        guard let tabID = terminal.tabID, store.send(.createBackgroundTerminalTab(
            workspaceID: location.workspaceID,
            tabID: tabID,
            panelID: terminal.panelID,
            terminalCWD: directory
        )) else {
            throw CoordinatorError("Toastty could not open a terminal in the coordinator's workspace.")
        }
        if terminal.replacedPanelID == nil {
            // Nothing to replace: the new terminal is the coordinator's now.
            adoptReplacement(terminal, workspaceID: location.workspaceID)
        }
        return terminal
    }

    /// Makes a new terminal the coordinator's and closes the one it
    /// replaces, which ends the agent that ran there.
    private func adoptReplacement(_ terminal: StartTerminal, workspaceID: UUID) {
        guard let tabID = terminal.tabID else { return }
        guard store.send(.setCoordinatorPanel(panelID: terminal.panelID)) || location?.panelID == terminal.panelID else { return }
        _ = store.send(.selectWorkspaceTab(workspaceID: workspaceID, tabID: tabID))
        if let replacedPanelID = terminal.replacedPanelID {
            _ = store.send(.closePanel(panelID: replacedPanelID, preservesTabSelection: true))
        }
    }

    /// After a start that failed: the terminal that was to replace the
    /// coordinator's goes, and the old terminal with its agent stays. When
    /// the old terminal closed meanwhile, the new one is all there is.
    private func abandonReplacement(_ terminal: StartTerminal) {
        guard let replacedPanelID = terminal.replacedPanelID else { return }
        if location?.panelID == replacedPanelID {
            _ = store.send(.closePanel(panelID: terminal.panelID, preservesTabSelection: true))
        } else {
            _ = store.send(.setCoordinatorPanel(panelID: terminal.panelID))
        }
    }

    static func startFailureReason(for error: any Error) -> String {
        if let error = error as? CoordinatorError {
            return error.message
        }
        guard let launchError = error as? AgentLaunchError else {
            return "The coordinator's agent did not start: \(error.localizedDescription)"
        }
        switch launchError {
        case .panelBusy, .terminalUnavailable:
            return "The coordinator's terminal is busy or not ready. Restart Coordinator starts the agent in a new terminal."
        case .commandDeliveryUncertain:
            return "The agent command may not have reached the terminal. Check the coordinator's terminal before you restart it."
        default:
            return "The coordinator's agent did not start: \(launchError.localizedDescription)"
        }
    }

    // MARK: - Send

    /// Gives the coordinator's agent a message. The text is typed now when
    /// the agent is at an open prompt, and waits in order otherwise: while
    /// the agent works, while the user has a draft in that terminal, and
    /// while no agent runs. One entry is typed for each open prompt.
    ///
    /// This is the one way into the coordinator for the chat's composer,
    /// quick entry, `coordinator send` and Toastty's own digests, so their
    /// text cannot interleave. It never types into a running turn: only the
    /// chat's composer steers, through `sendUserText`, and "Steer now"
    /// on a waiting message, through `steerQueuedEntry`.
    ///
    /// Pass `byUser: true` only when a person sent the message: it is then
    /// saved until it is typed, and waits across an app quit. `id` names
    /// the message for its sender; the conversation's echo of a typed
    /// message carries it.
    ///
    /// With `queueWhenHeld` off, text that cannot be typed now is not kept:
    /// the answer is `held`, and the caller sends its text again later. A
    /// caller that keeps its own durable copy uses this, so its text can
    /// change while it waits and is typed at most once. Such text never
    /// goes in front of entries that wait in the queue.
    ///
    /// `attachmentFolders` names the folders of attached files that the
    /// message owns (`QueuedEntry.attachmentFolders`).
    @discardableResult
    func send(
        _ text: String,
        queueWhenHeld: Bool = true,
        byUser: Bool = false,
        id: String = UUID().uuidString,
        attachmentFolders: [String] = []
    ) throws -> SendResult {
        // The entry keeps the text as it is typed, which is also how the
        // agent's conversation echoes it.
        let text = AgentPasteText.keepingImagePathsAsText(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard text.isEmpty == false else {
            throw CoordinatorError("The message is empty.")
        }
        dropQueueOfAClosedCoordinator()
        guard let location else {
            throw CoordinatorError("There is no coordinator. Open it first.")
        }
        let entry = QueuedEntry(id: id, text: text, byUser: byUser, attachmentFolders: attachmentFolders)
        guard queueWhenHeld else {
            guard queuedEntries.isEmpty else { return .held(hold ?? .awaitingTurn) }
            switch typeAtOpenPrompt(entry, location: location, moment: now(), isSendersOwnCall: true) {
            case .typed(.delivered): return .sent
            case .typed: return .sentUnconfirmed
            case .held(let reason, _): return .held(reason)
            }
        }
        guard queuedEntries.count + pausedEntries.count < Self.maximumQueuedEntries else {
            throw CoordinatorError("The coordinator already has \(Self.maximumQueuedEntries) messages waiting.")
        }
        queuedEntries.append(entry)
        let waitingBefore = queuedEntries.count - 1
        switch drain(isSendersOwnCall: true) {
        case .delivered? where waitingBefore == 0:
            return .sent
        case .uncertain? where waitingBefore == 0:
            return .sentUnconfirmed
        default:
            return .queued(position: queuedEntries.count, hold: hold ?? .awaitingTurn)
        }
    }

    // MARK: - Steer

    /// Whether a message of the user's would go into the coordinator's
    /// running turn now: a turn runs in an agent that takes a steer (Claude
    /// Code or Codex), no question or permission waits for an answer, no
    /// text typed in the terminal touched the turn, the terminal takes
    /// input, no steer was refused in this turn, and no restart is under
    /// way.
    var canSteer: Bool {
        steerTarget(at: now()) != nil
    }

    /// The running turn a steer goes into.
    private struct SteerTarget {
        let subscription: any LocalConversationSubscription
        let session: SessionRecord
        let conversationID: RemoteConversationID
        let turnEpoch: RemoteInputEpoch
    }

    private func steerTarget(at moment: Date) -> SteerTarget? {
        // During a restart the running agent is about to end.
        guard isStarting == false,
              let session,
              !session.isStartingRestore,
              session.status?.kind != .needsApproval,
              ProviderTranscriptSupport.isManagedProvider(session.agent),
              // The host checks the same before it types.
              promptState(session.panelID) != .unavailable,
              promptState(session.panelID) != .exited,
              let subscription = syncConversationSubscription(),
              let summary = subscription.snapshot(at: moment)?.summary,
              let control = summary.inputControl,
              // The host's own answer: a turn runs, the agent takes a
              // steer, and no local input touched the turn.
              control.canSteer,
              let turnEpoch = control.turnEpoch,
              turnEpoch != turnThatRefusedASteer else { return nil }
        if case .pendingInteraction = summary.inputAvailability { return nil }
        return SteerTarget(
            subscription: subscription,
            session: session,
            conversationID: summary.conversationID,
            turnEpoch: turnEpoch
        )
    }

    /// Sends the user's text from the chat's composer. With `steering`,
    /// the message goes into the coordinator's running turn when that turn
    /// can take it (`canSteer`), in front of anything that waits. Otherwise,
    /// and when the turn refuses the steer, it goes as `send(byUser: true)`
    /// sends it: typed at an open prompt, or queued and saved.
    @discardableResult
    func sendUserText(
        _ text: String,
        steering: Bool,
        id: String = UUID().uuidString,
        attachmentFolders: [String] = []
    ) throws -> SendResult {
        let text = AgentPasteText.keepingImagePathsAsText(text.trimmingCharacters(in: .whitespacesAndNewlines))
        // The user goes on from the cut-off turn: its notice has done its
        // work once the message is taken.
        var didSend = false
        defer { if didSend { dismissCutOffMessage() } }
        if steering, text.isEmpty == false {
            switch steer(QueuedEntry(id: id, text: text, byUser: true, attachmentFolders: attachmentFolders)) {
            case .delivered?: didSend = true; return .steered
            case .uncertain?: didSend = true; return .steeredUnconfirmed
            case .unavailable?, nil: break
            }
        }
        let result = try send(text, byUser: true, id: id, attachmentFolders: attachmentFolders)
        didSend = true
        return result
    }

    /// Types a waiting message of the user's into the running turn, for
    /// "Steer now" on its row. The message then leaves the queue and the
    /// saved file. When the turn cannot take it, it waits as before and
    /// this throws.
    func steerQueuedEntry(id: String) throws {
        guard let entry = (queuedEntries + pausedEntries).first(where: { $0.id == id }) else {
            throw CoordinatorError("The message was typed or removed already.")
        }
        guard entry.canBeSteered else {
            throw CoordinatorError("Only a message you wrote in the chat can go into the coordinator's turn. This one waits for the turn's end.")
        }
        guard steer(entry) != nil else {
            throw CoordinatorError("The coordinator's turn did not take the message. It still waits.")
        }
        queuedEntries.removeAll { $0.id == id }
        pausedEntries.removeAll { $0.id == id }
        typingEntryID = nil
        // Saves the queue without the message.
        drain()
    }

    /// Types the entry into the running turn through the conversation's
    /// steer path, under the turn the conversation shows now. A person
    /// asked for it now, so it is the user's input. Returns the delivery,
    /// or `nil` when nothing was typed.
    private func steer(_ entry: QueuedEntry) -> TerminalInputDeliveryResult? {
        // Also a quick entry message that Edit put back into the chat's
        // field keeps Toastty's first line, and waits.
        guard entry.canBeSteered else { return nil }
        let moment = now()
        guard let target = steerTarget(at: moment) else { return nil }
        // A saved entry: the file says that it is being typed, so a crash
        // in this moment cannot type it twice.
        guard noteTypingStarts(entry) else { return nil }
        directSendInProgress = entry
        let result = target.subscription.send(RemoteMessageSendRequest(
            conversationID: target.conversationID,
            clientRequestID: entry.id,
            expectedInputEpoch: target.turnEpoch,
            text: entry.text,
            deliveryMode: .steer
        ), byUser: true)
        directSendInProgress = nil
        switch result {
        case .accepted, .duplicate:
            noteTyped(entry, session: target.session, result: .delivered, throughConversation: true, steered: true)
            return .delivered
        case .uncertain:
            noteTyped(entry, session: target.session, result: .uncertain, throughConversation: true, steered: true)
            return .uncertain
        case .queued, .rejected:
            // The turn ended or changed between the snapshot and the send,
            // or the terminal did not take the text. The controls say Queue
            // for the rest of this turn, as the send does.
            noteTypingDidNotHappen()
            turnThatRefusedASteer = target.turnEpoch
            ToasttyLog.info("The coordinator's turn did not take a steer", category: .tasks, metadata: [
                "session_id": target.session.sessionID,
                "result": String(describing: result),
            ])
            return nil
        }
    }

    /// Stops the coordinator's running turn, as Escape in its terminal
    /// does. Entries that wait are set aside, so none starts a new turn
    /// right after the stop: they wait until `resumeQueue`.
    func stopTurn() throws {
        guard let subscription = syncConversationSubscription() else {
            throw CoordinatorError("The coordinator has no turn to stop.")
        }
        guard let summary = subscription.snapshot(at: now())?.summary,
              let turnEpoch = summary.inputControl?.turnEpoch else {
            throw CoordinatorError("The coordinator is not working on a turn.")
        }
        switch subscription.interrupt(RemoteConversationInterruptRequest(
            conversationID: summary.conversationID,
            expectedTurnEpoch: turnEpoch
        )) {
        case .accepted:
            // The stop set the waiting entries aside already: see
            // `setWaitingEntriesAside`.
            ToasttyLog.info("Stopped the coordinator's turn", category: .tasks, metadata: [
                "set_aside": String(pausedEntries.count),
            ])
        case .rejected(let reason):
            throw CoordinatorError("Toastty could not stop the coordinator's turn (\(reason.rawValue)).")
        }
    }

    /// A Stop from any app, this chat's or a paired phone's, ended the
    /// coordinator's turn. Entries that wait are set aside, so none starts
    /// a new turn right after the stop: they wait until `resumeQueue`. The
    /// conversation calls this before the stopped turn's end can open the
    /// prompt.
    private func setWaitingEntriesAside() {
        // Also a Stop that sets none of these aside holds the messages of
        // the conversation's own queue: it names them.
        heldSetToken = UUID().uuidString
        guard queuedEntries.isEmpty == false else { return }
        ToasttyLog.info("Set the coordinator's waiting messages aside after a stop", category: .tasks, metadata: [
            "set_aside": String(queuedEntries.count),
        ])
        pausedEntries.append(contentsOf: queuedEntries)
        queuedEntries.removeAll()
        drain()
    }

    /// Lets the entries that a stop set aside go again, before any entry
    /// that came later.
    func resumeQueue() {
        guard pausedEntries.isEmpty == false else { return }
        // The user sends an interrupted entry again: it is typed as any
        // other.
        queuedEntries.insert(contentsOf: pausedEntries.map { entry in
            var entry = entry
            entry.typingWasInterrupted = false
            entry.quitBeforeTaken = false
            return entry
        }, at: 0)
        pausedEntries.removeAll()
        drain()
    }

    /// Takes a waiting entry out of the queue. Returns it, or `nil` when it
    /// was typed or removed already. With `discardingAttachments`, the
    /// folders that it owns go too: the message will not be sent. Without
    /// it they stay, for a caller that sends the entry's text again.
    ///
    /// The saved file changes first. When it cannot be saved without the
    /// entry, nothing changes and this throws: a relaunch would bring the
    /// entry back, and type it without its files. An entry that the file
    /// never held goes also then, since no relaunch knows of it.
    @discardableResult
    func removeQueuedEntry(id: String, discardingAttachments: Bool = false) throws -> QueuedEntry? {
        var queued = queuedEntries
        var paused = pausedEntries
        let removed: QueuedEntry
        if let index = queued.firstIndex(where: { $0.id == id }) {
            removed = queued.remove(at: index)
        } else if let index = paused.firstIndex(where: { $0.id == id }) {
            removed = paused.remove(at: index)
        } else {
            return nil
        }
        guard saveQueue(queueSnapshot(queued: queued, paused: paused)) || savedQueueLists(removed) == false else {
            ToasttyLog.warning("Kept a waiting message for the coordinator: the queue could not be saved without it", category: .tasks)
            throw CoordinatorError(
                "Toastty could not save the waiting messages, so the message still waits. Try Remove again."
            )
        }
        queuedEntries = queued
        pausedEntries = paused
        if discardingAttachments {
            attachments.discard(folders: removed.attachmentFolders)
        }
        drain()
        return removed
    }

    /// Reopens a prompt that text typed in the coordinator's terminal holds
    /// closed. Call it only after the user said that the agent's prompt
    /// holds none of their text: the next entry is then typed there.
    /// Returns whether the prompt reopened.
    @discardableResult
    func releaseUserDraft() -> Bool {
        guard let subscription = syncConversationSubscription() else { return false }
        guard let summary = subscription.snapshot(at: now())?.summary,
              case .localDraft(let draftEpoch) = summary.inputAvailability else { return false }
        let result = subscription.releaseLocalDraft(RemoteConversationLocalDraftReleaseRequest(
            conversationID: summary.conversationID,
            expectedDraftEpoch: draftEpoch
        ))
        guard result == .released else { return false }
        drain()
        return true
    }

    /// What a start of the direct session's conversation does first, with
    /// no process: tests seed the saved record and call this.
    func recoverDirectTurnForTesting(resumes: Bool) {
        recoverDirectTurn(resumes: resumes)
    }

    /// What the end of the direct session's process notes, with no
    /// process: tests call this, then take the session away.
    func noteDirectSessionEndedForTesting(reason: String, agent: AgentKind = .claude, needsSignIn: Bool = false) {
        noteDirectSessionEnded(reason: reason, agent: agent, signInAgent: needsSignIn ? agent : nil)
    }

    /// The agent's conversation shows an open prompt now.
    var promptIsOpenForTesting: Bool {
        syncConversationSubscription()?.snapshot(at: now())?.summary.inputAvailability.allowsRemoteSend == true
    }

    /// The message was typed by this controller in this run of the app.
    func didType(messageID: String) -> Bool {
        typedMessageIDs.contains(messageID)
    }

    // MARK: - Quiet turns

    /// The keys of the digests whose turn the coordinator marked quiet,
    /// oldest first (`CoordinatorWakeState.quietDigestKeys`). The service
    /// that keeps the wake state sets it, and sends `quietDigestChanges`
    /// when the keys change.
    var quietDigestKeys: () -> [String] = { [] }
    /// Sends when `quietDigestKeys` changes: a turn is marked quiet, a mark
    /// is removed or forgotten, or another coordinator starts. Paired
    /// devices fold the turns with the Mac's chat (`RemoteAccessService`).
    let quietDigestChanges = PassthroughSubject<Void, Never>()

    /// Whether the message is a digest whose turn the coordinator marked
    /// quiet.
    func isQuietDigest(_ text: String) -> Bool {
        let keys = quietDigestKeys()
        return keys.isEmpty == false && keys.contains(CoordinatorWakeState.digestKey(text))
    }

    /// The newest text this controller typed into the agent, from any
    /// sender, as `CoordinatorWakeState.digestKey`, and when.
    private var lastTyped: (key: String, at: Date)?
    /// The wake turn that the coordinator marked quiet: its session, the
    /// key of the digest that started it, and what names the turn. The
    /// session's last turn end moves when its status ends the turn, and the
    /// conversation's turn epoch when its transcript does. Either can come
    /// first.
    private var quietTurn: QuietTurn?

    private struct QuietTurn {
        let sessionID: String
        let digestKey: String
        let previousTurnEndedAt: Date?
        let turnEpoch: RemoteInputEpoch?
    }

    /// The conversation's epoch of the turn that runs now.
    private func runningTurnEpoch(_ subscription: any LocalConversationSubscription) -> RemoteInputEpoch? {
        subscription.snapshot(at: now())?.summary.inputControl?.turnEpoch
    }

    /// The events read to find the newest message to the agent.
    private static let quietTurnEventLimit = 200

    /// The text of the newest message to the agent among its newest events,
    /// also one typed in its terminal, which does not pass through this
    /// controller. `nil` when no message is among them.
    private func newestMessageToTheAgent(_ subscription: any LocalConversationSubscription) -> String? {
        guard case .page(let page) = subscription.events(before: nil, limit: Self.quietTurnEventLimit) else { return nil }
        for event in page.events.reversed() {
            if case .userMessage(let payload) = event.payload { return payload.text }
        }
        return nil
    }

    /// Whether the turn that the digest with this key started still has no
    /// other message in it: this controller typed nothing after the digest,
    /// nobody typed in the terminal since, and the conversation shows no
    /// newer message. Each check covers what the others can miss: the
    /// conversation reads the transcript with a delay, and keys typed in
    /// the terminal do not pass through this controller.
    private func onlyTheDigestReached(_ digestKey: String, subscription: any LocalConversationSubscription) -> Bool {
        guard let lastTyped, lastTyped.key == digestKey else { return false }
        if let panelID = location?.panelID, let typedAt = sessionRuntimeStore.lastUserInputAt(panelID: panelID),
           typedAt > lastTyped.at {
            return false
        }
        // A turn with more events than the page holds started with the
        // digest that this controller typed last.
        guard let newest = newestMessageToTheAgent(subscription) else { return true }
        return CoordinatorWakeState.digestKey(newest) == digestKey
    }

    /// Marks the turn that runs now as quiet, when the digest with this key
    /// started it and no other message came into it. `false` changes
    /// nothing.
    func markQuietTurn(digestKey: String) -> Bool {
        guard let session,
              let subscription = syncConversationSubscription(),
              subscription.snapshot(at: now())?.summary.state == .working,
              onlyTheDigestReached(digestKey, subscription: subscription) else { return false }
        quietTurn = QuietTurn(
            sessionID: session.sessionID,
            digestKey: digestKey,
            previousTurnEndedAt: session.lastTurnEndedAt,
            turnEpoch: runningTurnEpoch(subscription)
        )
        return true
    }

    /// Removes the quiet mark, when the coordinator runs `coordinator wake`
    /// without `--quiet` after it marked the turn quiet: the last call of
    /// the turn decides. Returns whether the mark belonged to the turn that
    /// runs now, so that the caller also removes the saved mark. The mark
    /// of a turn that has ended stays.
    func unmarkQuietTurn(digestKey: String) -> Bool {
        guard let quietTurn, quietTurn.digestKey == digestKey else { return false }
        self.quietTurn = nil
        guard let session, session.sessionID == quietTurn.sessionID,
              session.lastTurnEndedAt == quietTurn.previousTurnEndedAt,
              let subscription = syncConversationSubscription(),
              runningTurnEpoch(subscription) == quietTurn.turnEpoch else { return false }
        return true
    }

    /// Whether the turn of this session that ends now is the quiet one, and
    /// no message came into it after the mark.
    func turnEndsQuietly(sessionID: String) -> Bool {
        guard let quietTurn, quietTurn.sessionID == sessionID,
              let subscription = syncConversationSubscription() else { return false }
        return onlyTheDigestReached(quietTurn.digestKey, subscription: subscription)
    }

    // MARK: - Turn ends

    /// A turn of the coordinator's agent ended, as its session reports it.
    struct TurnEnd: Equatable {
        let sessionID: String
        /// The turn ended with an error, such as an API error, and not
        /// normally.
        let failed: Bool
        /// `CoordinatorWakeState.digestKey` of the message that this
        /// controller typed at the open prompt and that started the turn.
        /// `nil` when something else started it, such as text typed in the
        /// terminal.
        let startedByKey: String?
    }

    /// Called at the end of each turn of the coordinator's agent. The
    /// service that keeps the wake state sets it.
    var onTurnEnd: ((TurnEnd) -> Void)?

    /// The coordinator's session and the end of its last turn, as the last
    /// change of the session store showed them.
    private var observedTurnEnd: (sessionID: String, endedAt: Date?)?
    /// The messages typed at an open prompt whose turns have not ended,
    /// oldest first.
    private var promptsAwaitingTurnEnd: [(sessionID: String, messageID: String, key: String, at: Date)] = []
    private static let rememberedPromptsAwaitingTurnEnd = 20

    /// Finds the end of a turn of the coordinator's agent in a change of
    /// the session store: its session's `lastTurnEndedAt` moves. The
    /// session's status then says how the turn ended. A turn belongs to
    /// the last message typed at an open prompt before the turn started.
    /// The agent's transcript can open the prompt before its status ends
    /// the turn, so the next message can be typed before the end is seen;
    /// that message waits for a later turn.
    private func noteTurnEnd(in registry: SessionRegistry) {
        guard let panelID = location?.panelID, let record = registry.activeSession(for: panelID) else {
            observedTurnEnd = nil
            return
        }
        let previous = observedTurnEnd
        observedTurnEnd = (record.sessionID, record.lastTurnEndedAt)
        // A direct session reports each turn's end itself, with the
        // messages that the turn answered (`noteDirectTurnEnd`).
        guard directSession?.sessionID != record.sessionID else { return }
        guard let previous, previous.sessionID == record.sessionID,
              let endedAt = record.lastTurnEndedAt, endedAt != previous.endedAt else { return }
        // The session store sets both from the same two times, so this is
        // the turn's start exactly.
        let startedAt = endedAt.addingTimeInterval(-(record.lastTurnDuration ?? 0))
        var startedByKey: String?
        if let index = promptsAwaitingTurnEnd.lastIndex(where: { $0.sessionID == record.sessionID && $0.at <= startedAt }) {
            startedByKey = promptsAwaitingTurnEnd[index].key
            // Older messages had their turns, or none that was seen.
            promptsAwaitingTurnEnd.removeFirst(index + 1)
        }
        onTurnEnd?(TurnEnd(sessionID: record.sessionID, failed: record.status?.kind == .error, startedByKey: startedByKey))
    }

    /// Types the first queued entry when the prompt is open. Returns that
    /// delivery's result, or `nil` when nothing was typed.
    @discardableResult
    private func drain(isSendersOwnCall: Bool = false) -> TerminalInputDeliveryResult? {
        recheckTask?.cancel()
        recheckTask = nil
        dropQueueOfAClosedCoordinator()
        defer {
            let waiting = queuedEntries.count + pausedEntries.count
            if queuedCount != waiting { queuedCount = waiting }
            saveQueue()
        }
        guard let location, let entry = queuedEntries.first else {
            setHold(nil)
            return nil
        }
        let moment = now()
        // Only the entry its sender just gave is typed in the sender's own
        // call. Any other entry was queued earlier.
        let isSendersOwnCall = isSendersOwnCall && queuedEntries.count == 1
        switch typeAtOpenPrompt(entry, location: location, moment: moment, isSendersOwnCall: isSendersOwnCall) {
        case .held(let reason, let recheckAt):
            setHold(reason)
            if let recheckAt { scheduleRecheck(at: recheckAt, from: moment) }
            return nil
        case .typed(let result):
            queuedEntries.removeFirst()
            typingEntryID = nil
            if queuedEntries.isEmpty {
                setHold(nil)
            } else {
                // Sets the hold of the next entry, which waits for this
                // one's turn.
                drain()
            }
            return result
        }
    }

    private enum TypingOutcome {
        /// `delivered` or `uncertain`: the text is in the terminal.
        case typed(TerminalInputDeliveryResult)
        /// `recheckAt` is set when the hold can lift without a change to
        /// the session.
        case held(CoordinatorSendHold, recheckAt: Date?)
    }

    /// The one place that types into the coordinator: it types the entry
    /// when the agent's prompt is open, and says why not otherwise.
    ///
    /// An agent whose conversation Toastty reads gets the text through
    /// that conversation's send path. That path also serves a paired
    /// phone, so one check of the prompt covers every sender, and each
    /// open prompt is used once. Any other agent gets the text through
    /// `CoordinatorSendGate`, which rests on the session's reported status.
    private func typeAtOpenPrompt(
        _ entry: QueuedEntry,
        location: CoordinatorLocation,
        moment: Date,
        isSendersOwnCall: Bool
    ) -> TypingOutcome {
        // During a restart the agent that still runs is about to end with
        // its terminal: text typed there would be lost. The start drains
        // the queue when it ends.
        guard !isStarting, session?.isStartingRestore != true else {
            return .held(.agentStarting, recheckAt: nil)
        }
        if session?.status?.claudeFableQuota != nil, !entry.byUser {
            return .held(.awaitingTurn, recheckAt: nil)
        }
        if let session, ProviderTranscriptSupport.isManagedProvider(session.agent),
           let subscription = syncConversationSubscription() {
            return typeThroughConversation(
                entry,
                subscription: subscription,
                session: session,
                moment: moment,
                // A queued entry was the user's action when it was queued,
                // not now that Toastty types it.
                byUser: entry.byUser && isSendersOwnCall
            )
        }
        switch CoordinatorSendGate.decide(promptFacts(location: location), now: moment) {
        case .hold(let reason, let recheckAt):
            return .held(reason, recheckAt: recheckAt)
        case .open:
            break
        }
        // `open` implies a session and its panel.
        guard let panelID = location.panelID, let session else {
            return .held(.noSession, recheckAt: nil)
        }
        guard noteTypingStarts(entry) else {
            return .held(.notSaved, recheckAt: moment.addingTimeInterval(Self.saveRetryInterval))
        }
        let result = deliverText(entry.text, panelID)
        switch result {
        case .unavailable:
            noteTypingDidNotHappen()
            return .held(.terminalUnavailable, recheckAt: moment.addingTimeInterval(CoordinatorSendGate.pollInterval))
        case .delivered, .uncertain:
            lastDelivery = CoordinatorPromptFacts.Delivery(
                sessionID: session.sessionID,
                at: moment,
                submitConfirmed: result == .delivered
            )
            noteTyped(entry, session: session, result: result, throughConversation: false)
            return .typed(result)
        }
    }

    /// Types the entry through the conversation's send path, under the
    /// prompt epoch the conversation shows now.
    private func typeThroughConversation(
        _ entry: QueuedEntry,
        subscription: any LocalConversationSubscription,
        session: SessionRecord,
        moment: Date,
        byUser: Bool
    ) -> TypingOutcome {
        guard let summary = subscription.snapshot(at: moment)?.summary else {
            // Toastty does not know the agent's conversation yet. Its first
            // report does not always change the session.
            return .held(.agentStarting, recheckAt: moment.addingTimeInterval(CoordinatorSendGate.pollInterval))
        }
        let epoch: RemoteInputEpoch
        switch summary.inputAvailability {
        case .openPrompt(let openEpoch):
            epoch = openEpoch
        case .localDraft:
            return .held(.userDraft, recheckAt: nil)
        case .pendingInteraction:
            return .held(.busy, recheckAt: nil)
        case .unavailable(let reason):
            // Toastty made this conversation when it launched the agent.
            // Until the agent reports its session, the prompt is closed
            // because the agent is not up, not because of its state.
            return .held(summary.state == .starting ? .agentStarting : Self.hold(for: reason), recheckAt: nil)
        }
        // The terminal of a direct session shows nothing of the agent, so
        // a dialog that its text looks like is not the agent's.
        if session.agent == .claude, directSession?.sessionID != session.sessionID,
           terminals?.claudeHasNativeDialog(panelID: session.panelID) == true {
            return .held(.terminalDialog, recheckAt: moment.addingTimeInterval(CoordinatorSendGate.pollInterval))
        }
        guard noteTypingStarts(entry) else {
            return .held(.notSaved, recheckAt: moment.addingTimeInterval(Self.saveRetryInterval))
        }
        directSendInProgress = entry
        let result = subscription.send(RemoteMessageSendRequest(
            conversationID: summary.conversationID,
            clientRequestID: entry.id,
            expectedInputEpoch: epoch,
            text: entry.text
        ), byUser: byUser)
        directSendInProgress = nil
        switch result {
        case .accepted, .duplicate:
            noteTyped(entry, session: session, result: .delivered, throughConversation: true)
            return .typed(.delivered)
        case .uncertain:
            noteTyped(entry, session: session, result: .uncertain, throughConversation: true)
            return .typed(.uncertain)
        case .queued:
            // Not reached: the request asks for the open prompt.
            noteTypingDidNotHappen()
            return .held(.busy, recheckAt: nil)
        case .rejected(let reason):
            noteTypingDidNotHappen()
            switch reason {
            case .localDraftPresent:
                return .held(.userDraft, recheckAt: nil)
            case .pendingInteraction:
                return .held(.busy, recheckAt: nil)
            case .surfaceUnavailable:
                return .held(.terminalUnavailable, recheckAt: moment.addingTimeInterval(CoordinatorSendGate.pollInterval))
            case .notBound:
                return .held(.agentStarting, recheckAt: moment.addingTimeInterval(CoordinatorSendGate.pollInterval))
            default:
                // The prompt changed between the snapshot and the send. The
                // conversation reports its next state.
                return .held(.promptNotOpen, recheckAt: moment.addingTimeInterval(CoordinatorSendGate.pollInterval))
            }
        }
    }

    private static func hold(for reason: RemoteInputUnavailableReason) -> CoordinatorSendHold {
        switch reason {
        case .starting:
            .agentStarting
        case .working:
            .busy
        case .surfaceUnavailable:
            .terminalUnavailable
        case .ended, .offline:
            .noSession
        case .interrupted, .error, .sessionWritesDisabled, .unknownProviderState:
            .promptNotOpen
        }
    }

    private func noteTyped(
        _ entry: QueuedEntry,
        session: SessionRecord,
        result: TerminalInputDeliveryResult,
        throughConversation: Bool,
        steered: Bool = false
    ) {
        typedMessageIDs.append(entry.id)
        if typedMessageIDs.count > Self.rememberedTypedMessages {
            typedMessageIDs.removeFirst(typedMessageIDs.count - Self.rememberedTypedMessages)
        }
        let typed = (key: CoordinatorWakeState.digestKey(entry.text), at: now())
        lastTyped = typed
        // A steer goes into a turn that runs already.
        if steered == false {
            promptsAwaitingTurnEnd.append((session.sessionID, entry.id, typed.key, typed.at))
            if promptsAwaitingTurnEnd.count > Self.rememberedPromptsAwaitingTurnEnd {
                promptsAwaitingTurnEnd.removeFirst()
            }
        }
        ToasttyLog.info("Typed a message into the coordinator", category: .tasks, metadata: [
            "session_id": session.sessionID,
            "submit_confirmed": result == .delivered ? "true" : "false",
            "path": throughConversation ? "conversation" : "status_gate",
            "mode": steered ? "steer" : "prompt",
            "by_user": entry.byUser ? "true" : "false",
            "queue_depth": String(max(0, queuedEntries.count - 1)),
        ])
        typedEntries.send(TypedEntry(
            id: entry.id, text: entry.text, echoesInConversation: throughConversation, steered: steered
        ))
    }

    private func dropQueueOfAClosedCoordinator() {
        let workspaceID = location?.workspaceID
        guard workspaceID != queueWorkspaceID else { return }
        // Their coordinator is gone, and with it the reason to keep the
        // files of the messages that waited for it.
        for entry in queuedEntries + pausedEntries {
            attachments.discard(folders: entry.attachmentFolders)
        }
        queuedEntries.removeAll()
        pausedEntries.removeAll()
        deviceQueuedMessages.removeAll()
        typingEntryID = nil
        lastDelivery = nil
        queueWorkspaceID = workspaceID
        saveQueue()
    }

    // MARK: - The saved queue

    /// Puts back the user's messages that waited when Toastty quit. They
    /// belong to the coordinator's workspace that they were sent to: a
    /// queue saved for another one is dropped with its files.
    private func restoreQueue() {
        guard let queueFileURL, let snapshot = CoordinatorQueueSnapshot.load(from: queueFileURL) else { return }
        guard let workspaceID = location?.workspaceID, snapshot.workspaceID == workspaceID else {
            for entry in snapshot.queued + snapshot.paused {
                attachments.discard(folders: entry.ownedAttachmentFolders)
            }
            try? CoordinatorQueueSnapshot.remove(at: queueFileURL)
            ToasttyLog.info("Dropped saved messages of a coordinator that is gone", category: .tasks, metadata: [
                "count": String(snapshot.queued.count + snapshot.paused.count),
            ])
            return
        }
        var queued = snapshot.queued.map {
            QueuedEntry(
                id: $0.id, text: $0.text, byUser: true, attachmentFolders: $0.ownedAttachmentFolders, originalID: $0.originalID
            )
        }
        var paused = snapshot.paused.map {
            QueuedEntry(
                id: $0.id,
                text: $0.text,
                byUser: true,
                typingWasInterrupted: $0.typingWasInterrupted ?? false,
                quitBeforeTaken: $0.quitBeforeTaken ?? false,
                attachmentFolders: $0.ownedAttachmentFolders,
                originalID: $0.originalID
            )
        }
        // Toastty quit after it started to type this entry and before it
        // saved that the entry was typed. Whether the coordinator has it is
        // not known, so it is not typed again without the user.
        if let typingEntryID = snapshot.typingEntryID {
            if let index = queued.firstIndex(where: { $0.id == typingEntryID }) {
                var interrupted = queued.remove(at: index)
                interrupted.typingWasInterrupted = true
                paused.insert(interrupted, at: 0)
            } else if let index = paused.firstIndex(where: { $0.id == typingEntryID }) {
                // A paused entry that "Steer now" was typing.
                paused[index].typingWasInterrupted = true
            }
        }
        // A paired device's messages that waited in the conversation's
        // queue, which a quit emptied. They keep their IDs, so that the
        // device that sent one shows it as this entry. They come after the
        // paused entries: they were queued behind what waited.
        var fromDevices = 0
        for saved in snapshot.deviceQueued ?? []
        where (queued + paused).contains(where: { $0.id == saved.id }) == false {
            paused.append(heldEntry(fromDevice: DeviceQueuedMessage(saved)).entry)
            fromDevices += 1
        }
        queueWorkspaceID = workspaceID
        queuedEntries = queued
        pausedEntries = paused
        if paused.isEmpty == false { heldSetToken = UUID().uuidString }
        queuedCount = queued.count + paused.count
        savedQueue = snapshot
        saveQueue()
        ToasttyLog.info("Restored the messages that waited for the coordinator", category: .tasks, metadata: [
            "queued": String(queued.count),
            "paused": String(paused.count),
            "from_devices": String(fromDevices),
        ])
    }

    /// How long a message whose typing could not be saved waits before
    /// Toastty tries again.
    static let saveRetryInterval: TimeInterval = 5

    /// Writes the user's waiting messages when they changed. Every change
    /// of the queue ends here, so the file is the queue at each moment
    /// that Toastty can quit. Returns whether the file now holds the queue.
    @discardableResult
    private func saveQueue() -> Bool {
        let isSaved = saveQueue(queueSnapshot())
        if recoveredMessagesNotSaved.isEmpty == false {
            if isSaved { recoveredMessagesNotSaved = [] }
            saveDirectSessionTurnState()
        }
        return isSaved
    }

    /// Writes `snapshot` when the file holds another queue. Returns whether
    /// the file now holds `snapshot`.
    private func saveQueue(_ snapshot: CoordinatorQueueSnapshot?) -> Bool {
        guard let queueFileURL else { return true }
        guard snapshot != savedQueue else { return true }
        do {
            if let snapshot {
                try snapshot.save(to: queueFileURL)
            } else {
                try CoordinatorQueueSnapshot.remove(at: queueFileURL)
            }
            savedQueue = snapshot
            return true
        } catch {
            // `savedQueue` stays as it was, so the next change writes again.
            ToasttyLog.warning("Could not save the messages that wait for the coordinator", category: .tasks, metadata: [
                "path": queueFileURL.path, "error": error.localizedDescription,
            ])
            return false
        }
    }

    /// The file's content for the queue, or for `queued` and `paused` in
    /// its place: a change that is saved before it is made.
    private func queueSnapshot(
        queued: [QueuedEntry]? = nil,
        paused: [QueuedEntry]? = nil
    ) -> CoordinatorQueueSnapshot? {
        guard let workspaceID = queueWorkspaceID else { return nil }
        let queued = (queued ?? queuedEntries).filter(\.byUser)
        let paused = (paused ?? pausedEntries).filter(\.byUser)
        guard queued.isEmpty == false || paused.isEmpty == false || deviceQueuedMessages.isEmpty == false else { return nil }
        return CoordinatorQueueSnapshot(
            workspaceID: workspaceID,
            queued: queued.map {
                .init(id: $0.id, text: $0.text, attachmentFolders: $0.attachmentFolders, originalID: $0.originalID)
            },
            paused: paused.map {
                .init(
                    id: $0.id,
                    text: $0.text,
                    typingWasInterrupted: $0.typingWasInterrupted ? true : nil,
                    quitBeforeTaken: $0.quitBeforeTaken ? true : nil,
                    attachmentFolders: $0.attachmentFolders,
                    originalID: $0.originalID
                )
            },
            typingEntryID: typingEntryID,
            deviceQueued: deviceQueuedMessages.isEmpty
                ? nil
                : deviceQueuedMessages.map {
                    .init(id: $0.id, text: $0.text, files: $0.files.isEmpty ? nil : $0.files)
                }
        )
    }

    /// A message that a paired device queued for the coordinator's
    /// conversation.
    struct DeviceQueuedMessage: Equatable {
        var id: String
        /// The device's text. Without the attached files when `files` lists
        /// them.
        var text: String
        /// The files that the device attached, as Toastty stored the
        /// upload, with the names that the user gave them.
        var files: [CoordinatorQueueSnapshot.AttachedFile] = []

        init(id: String, text: String, files: [CoordinatorQueueSnapshot.AttachedFile] = []) {
            self.id = id
            self.text = text
            self.files = files
        }

        init(_ saved: CoordinatorQueueSnapshot.DeviceEntry) {
            self.init(id: saved.id, text: saved.text, files: saved.files ?? [])
        }

        /// The text as Toastty types it: the device's text, then the
        /// uploads it names.
        var typedText: String {
            RemoteAttachmentDeliveryText.text(text, paths: files.map(\.path))
        }
    }

    /// The messages of paired devices that wait in the send queue of the
    /// coordinator's conversation now. That queue is in memory, so a quit
    /// of Toastty would lose them: they are saved with the coordinator's
    /// queue, and the next launch puts them back as paused entries that say
    /// they were not sent (`restoreQueue`).
    func noteDeviceQueuedMessages(_ messages: [DeviceQueuedMessage]) {
        dropQueueOfAClosedCoordinator()
        guard messages != deviceQueuedMessages else { return }
        deviceQueuedMessages = messages
        saveQueue()
    }

    /// The device messages that `holdMessagesOfEndedConversation` took.
    struct HeldDeviceMessages: Equatable {
        /// The messages that wait with the paused entries now.
        var ids: Set<String> = []
        /// The held messages whose uploads must stay: their files could not
        /// be copied, so the entry names the uploads, or the queue file
        /// could not be written, so the saved copy still names them.
        var keepsUploads: Set<String> = []
    }

    /// The coordinator's conversation ended while paired devices' messages
    /// waited in its send queue, which ends with it: its agent ended by
    /// itself, or another agent took its terminal. Each message waits with
    /// the paused entries, as after a quit (`restoreQueue`): under the
    /// device's ID, marked as not sent, its files copied into the
    /// coordinator's folder. Toastty does not send it without a person.
    /// Without a coordinator nothing is held.
    func holdMessagesOfEndedConversation(_ messages: [DeviceQueuedMessage]) -> HeldDeviceMessages {
        dropQueueOfAClosedCoordinator()
        guard queueWorkspaceID != nil else { return HeldDeviceMessages() }
        var held = HeldDeviceMessages()
        var paused = pausedEntries
        for message in messages {
            held.ids.insert(message.id)
            // Held already, as after a relaunch that brought it back.
            guard (queuedEntries + paused).contains(where: { $0.id == message.id }) == false else { continue }
            let (entry, namesUploads) = heldEntry(fromDevice: message)
            paused.append(entry)
            if namesUploads { held.keepsUploads.insert(message.id) }
        }
        // The saved copy of each one is the held entry now.
        deviceQueuedMessages.removeAll { held.ids.contains($0.id) }
        if paused != pausedEntries {
            pausedEntries = paused
            heldSetToken = UUID().uuidString
            queuedCount = queuedEntries.count + pausedEntries.count
        }
        if saveQueue() == false {
            // A relaunch would restore the saved copies, which name the
            // uploads.
            held.keepsUploads.formUnion(messages.filter { $0.files.isEmpty == false }.map(\.id))
        }
        ToasttyLog.info("Held the messages that waited for the coordinator's ended conversation", category: .tasks, metadata: [
            "count": String(held.ids.count),
            "keeps_uploads": String(held.keepsUploads.count),
        ])
        return held
    }

    /// The paused entry for a paired device's message that the
    /// coordinator never took: under the device's ID, so the device shows
    /// it as this entry, and marked as not sent. Its files are copied into
    /// a folder of the coordinator's that the entry owns, so they stay
    /// while it waits and Remove deletes them, as for the Mac's own
    /// messages. `namesUploads` is true when the copy failed: the entry
    /// names the device's uploads then.
    private func heldEntry(fromDevice message: DeviceQueuedMessage) -> (entry: QueuedEntry, namesUploads: Bool) {
        guard message.files.isEmpty == false else {
            return (QueuedEntry(id: message.id, text: message.text, byUser: true, quitBeforeTaken: true), false)
        }
        let folder = UUID()
        do {
            let copies = try attachments.stage(
                message.files.map { URL(filePath: $0.path) },
                names: message.files.map(\.name),
                messageID: folder
            )
            let text = RemoteAttachmentDeliveryText.text(
                message.text, paths: copies.map { $0.path(percentEncoded: false) }
            )
            return (QueuedEntry(
                id: message.id, text: text, byUser: true, quitBeforeTaken: true,
                attachmentFolders: [folder.uuidString]
            ), false)
        } catch {
            ToasttyLog.warning("Could not copy the files of a paired device's message for the coordinator", category: .tasks, metadata: [
                "message_id": message.id, "error": error.localizedDescription,
            ])
            return (QueuedEntry(id: message.id, text: message.typedText, byUser: true, quitBeforeTaken: true), true)
        }
    }

    /// The IDs of the entries that the saved file lists.
    private var savedEntryIDs: Set<String> {
        Set(((savedQueue?.queued ?? []) + (savedQueue?.paused ?? [])).map(\.id))
    }

    /// Whether the saved file lists `entry`, so a relaunch would bring it
    /// back: also under the ID that it had before a recovery.
    private func savedQueueLists(_ entry: QueuedEntry) -> Bool {
        let saved = savedEntryIDs
        return saved.contains(entry.id) || entry.originalID.map(saved.contains) == true
    }

    /// Saves that a saved entry is being typed, before its text goes to
    /// the terminal. Returns `false` when the entry must not be typed now:
    /// the file lists it as waiting and could not be changed, so a
    /// relaunch would type it again. An entry that the file never held can
    /// be typed, since no relaunch knows of it. The entry is the first
    /// queued one, or for a steer any waiting one.
    private func noteTypingStarts(_ entry: QueuedEntry) -> Bool {
        guard entry.byUser, queueFileURL != nil,
              (queuedEntries + pausedEntries).contains(where: { $0.id == entry.id }) else { return true }
        typingEntryID = entry.id
        if saveQueue() { return true }
        typingEntryID = nil
        return savedQueueLists(entry) == false
    }

    /// The terminal did not take the text: the entry waits as before.
    private func noteTypingDidNotHappen() {
        guard typingEntryID != nil else { return }
        typingEntryID = nil
        saveQueue()
    }

    /// Whether an entry waits whose typing a quit interrupted.
    var hasInterruptedEntry: Bool {
        pausedEntries.contains(where: \.typingWasInterrupted)
    }

    // MARK: - Answering the agent's question

    /// The question card that the coordinator's agent shows now. `card` is
    /// its ID, which an answer names.
    struct OpenQuestion: Equatable {
        var card: String
        var header: String
        var question: String
        var options: [String]
    }

    /// The answer that `answerOpenQuestion` gave: the card it answered, the
    /// choice it took, and the text that the agent received.
    struct QuestionAnswer: Equatable {
        var card: OpenQuestion
        var chosenOption: String?
        var answer: String
    }

    /// The open question card that `answerOpenQuestion` can answer: the
    /// only one, with one question. `nil` without such a card.
    func openQuestion() -> OpenQuestion? {
        try? openQuestionCard().open
    }

    /// Answers the question card that the coordinator's agent shows now,
    /// for someone outside the chat. `card` names the card that the caller
    /// read, so an answer never lands on a later card. Pass exactly one of
    /// `option`, a choice's label, and `text`. The card must ask one
    /// question; permission prompts are not answered here.
    ///
    /// The agent receives the answer as text after Toastty's first line
    /// for `sender`, in the form of a message that `coordinator send`
    /// brings, so it never reads as the user's. The user answers in the
    /// chat or on a phone, without such a line. A `nil` sender answers as
    /// the user, as the chat's card does: only a test instance of a Debug
    /// build passes it (see `AppControlExecutor.terminalAnswersCountAsUser`).
    func answerOpenQuestion(
        card cardID: String,
        option: String?,
        text: String?,
        from sender: CoordinatorMessageHeader.Sender?
    ) throws -> QuestionAnswer {
        // Claude's hook trims the answer too, so `answer` is the text it receives.
        let trimmed = { (value: String?) -> String? in
            value.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let option = trimmed(option), text = trimmed(text)
        guard (option == nil) != (text == nil) else {
            throw CoordinatorError("Pass exactly one of option and text.")
        }
        let (subscription, conversationID, card, question, open) = try openQuestionCard()
        guard open.card == cardID else {
            throw CoordinatorError("The open card is another one: \(open.card). Read it with coordinator get.")
        }
        var answerText = text ?? ""
        var chosen: RemotePendingInteraction.Option?
        if let option {
            // The exact label first; else a label that differs only in case, when only one does.
            let caseless = question.options.filter { $0.label.compare(option, options: .caseInsensitive) == .orderedSame }
            guard let match = question.options.first(where: { $0.label == option })
                ?? (caseless.count == 1 ? caseless.first : nil) else {
                let labels = question.options.map { "\"\($0.label)\"" }.joined(separator: ", ")
                throw CoordinatorError("The card has no choice \"\(option)\". Its choices: \(labels).")
            }
            answerText = match.label
            chosen = match
        }
        let answer: String
        let reply: RemoteInteractionAnswer
        if let sender {
            // The sender's line goes first, and the choice goes as text after
            // it: a chosen option alone would reach the agent as the user's.
            answer = CoordinatorMessageHeader.message(from: sender, text: answerText)
            reply = RemoteInteractionAnswer(questionID: question.id, text: answer)
        } else {
            answer = answerText
            reply = chosen.map { RemoteInteractionAnswer(questionID: question.id, selectedOptionIDs: [$0.id]) }
                ?? RemoteInteractionAnswer(questionID: question.id, text: answer)
        }
        let request = RemoteQuestionAnswerRequest(
            conversationID: conversationID,
            interactionID: card.id,
            responseID: card.responseID ?? "",
            expectedInputEpoch: card.inputEpoch,
            clientRequestID: UUID().uuidString.lowercased(),
            answers: [reply]
        )
        switch subscription.answerQuestion(request) {
        case .submitted, .duplicate:
            return QuestionAnswer(card: open, chosenOption: chosen?.label, answer: answer)
        case .rejected(let reason):
            throw CoordinatorError("The answer was refused: \(reason.rawValue).")
        }
    }

    private func openQuestionCard() throws -> (
        subscription: any LocalConversationSubscription,
        conversationID: RemoteConversationID,
        card: RemotePendingInteraction,
        question: RemoteInteractionQuestion,
        open: OpenQuestion
    ) {
        guard let subscription = syncConversationSubscription(), let conversationID = subscription.conversationID else {
            throw CoordinatorError("The coordinator has no agent conversation.")
        }
        let cards = (subscription.snapshot(at: Date())?.pendingInteractions ?? []).filter {
            $0.kind == .question && $0.state == .pending && $0.responseID?.isEmpty == false
        }
        guard let card = cards.first, let questions = card.questions else {
            throw CoordinatorError("The coordinator shows no question card.")
        }
        guard cards.count == 1, questions.count == 1, let question = questions.first else {
            throw CoordinatorError("The card asks more than one question; answer it in the coordinator's chat.")
        }
        let open = OpenQuestion(
            card: card.id.rawValue,
            header: question.header,
            question: question.question,
            options: question.options.map(\.label)
        )
        return (subscription, conversationID, card, question, open)
    }

    // MARK: - The conversation the controller sends through

    /// Holds one subscription to the conversation in the coordinator's
    /// terminal for as long as that terminal exists, and returns it.
    ///
    /// Toastty must read the conversation the whole time, not only when a
    /// message waits. What decides whether the prompt is open is seen only
    /// while it happens: text the user types in the terminal, and the use
    /// of a prompt by a message. A reader that starts later would take a
    /// prompt with the user's draft in it, or a prompt just used, for an
    /// open one.
    @discardableResult
    private func syncConversationSubscription() -> (any LocalConversationSubscription)? {
        let panelID = conversationAccess == nil ? nil : location?.panelID
        if conversationSubscription?.panelID == panelID {
            return conversationSubscription
        }
        conversationObserver?.cancel()
        conversationObserver = nil
        conversationSubscription?.cancel()
        conversationSubscription = nil
        guard let panelID, let conversationAccess else { return nil }
        let subscription = conversationAccess.subscribeToConversation(inPanel: panelID)
        let changes = subscription.changes
        subscription.onStop = { [weak self] in self?.setWaitingEntriesAside() }
        conversationSubscription = subscription
        // A change can open the prompt for the next queued entry.
        conversationObserver = Task { @MainActor [weak self] in
            for await _ in changes {
                self?.drain()
            }
        }
        return subscription
    }

    private func promptFacts(location: CoordinatorLocation) -> CoordinatorPromptFacts {
        guard let panelID = location.panelID,
              let record = sessionRuntimeStore.sessionRegistry.activeSession(for: panelID) else {
            return CoordinatorPromptFacts(session: nil, isTerminalReady: false, lastDelivery: lastDelivery)
        }
        let terminalState = promptState(panelID)
        return CoordinatorPromptFacts(
            session: CoordinatorPromptFacts.Session(
                sessionID: record.sessionID,
                statusKind: record.status?.kind,
                startedAt: record.startedAt,
                lastTurnEndedAt: record.lastTurnEndedAt,
                lastTurnDuration: record.lastTurnDuration,
                // A provider Toastty follows reports its own session once
                // its process is up. Any other agent reports nothing, so
                // its status alone decides.
                hasReportedStart: ProviderTranscriptSupport.isManagedProvider(record.agent) == false
                    || sessionRuntimeStore.nativeSessionBindingConfirmation(for: record.sessionID) != nil
            ),
            isTerminalReady: terminalState != .unavailable && terminalState != .exited,
            lastUserInputAt: sessionRuntimeStore.lastUserInputAt(panelID: panelID),
            lastDelivery: lastDelivery
        )
    }

    private func setHold(_ next: CoordinatorSendHold?) {
        guard hold != next else { return }
        let previous = hold
        hold = next
        var metadata = terminalLogFacts()
        metadata["previous_hold"] = previous?.rawValue ?? "none"
        ToasttyLog.info("Changed why the coordinator's waiting message waits", category: .tasks, metadata: metadata)
        // A new reason while the terminal shows is the moment that a later
        // report asks about: record the next key presses again.
        if showsTerminal { terminalKeyLog.start() }
    }

    private func scheduleRecheck(at date: Date, from moment: Date) {
        let delay = max(0.05, date.timeIntervalSince(moment))
        recheckTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            self?.drain()
        }
    }
}
