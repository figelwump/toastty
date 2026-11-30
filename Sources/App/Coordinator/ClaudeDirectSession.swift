import CoreState
import Foundation
import RemoteProtocol

/// Whether the coordinator's Claude Code agent runs as a process of
/// Toastty's own, with no terminal between them (`ClaudeDirectSession`).
/// Off unless the user turns it on: a prototype for the user's own use.
///
/// Turn it on with
/// `defaults write com.GiantThings.toastty toastty.coordinator.claudeDirectSession -bool YES`,
/// or for one run with `TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION=1`. The
/// next start of the coordinator uses it.
enum CoordinatorDirectSessionSetting {
    static let defaultsKey = "toastty.coordinator.claudeDirectSession"
    static let environmentKey = "TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION"

    static func isOn(
        defaults: UserDefaults?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if let value = environment[environmentKey] {
            return value == "1"
        }
        return defaults?.bool(forKey: defaultsKey) ?? false
    }
}

/// What takes a direct session's observations and gives it input:
/// `RemoteAccessService`.
@MainActor
protocol DirectConversationSessionHost: AnyObject {
    func attachDirectSession(_ session: any DirectConversationSession)
    func detachDirectSession(_ session: any DirectConversationSession)
    func ingestDirectSessionObservations(
        _ observations: [ProviderTranscriptObservation],
        from session: any DirectConversationSession
    )
    /// Takes the text that the session's agent writes now
    /// (`ClaudeStreamSession.PartialText`), or `nil` when it has none. A
    /// text that went to the conversation comes here before the
    /// observations that carry it, so the host can name the text's rows to
    /// a remote reader before that reader gets the rows.
    func noteDirectSessionPartialText(
        _ text: ClaudeStreamSession.PartialText?,
        from session: any DirectConversationSession
    )
}

extension RemoteAccessService: DirectConversationSessionHost {}

/// One Claude Code process that Toastty runs for a conversation and talks to
/// in stream-json. `ClaudeStreamSession` holds the conversation's state and
/// makes the lines. `ClaudeStreamProcess` runs the process. This class
/// joins them to the app: observations go to `host`, and the owner hears of
/// each turn's end and of the session's end.
@MainActor
final class ClaudeDirectSession: DirectConversationSession {
    let panelID: UUID
    /// Toastty's ID of the managed session, as in the session registry.
    let sessionID: String

    private var model: ClaudeStreamSession
    private var process: ClaudeStreamProcess?
    private weak var host: (any DirectConversationSessionHost)?
    private let onTurnEnd: @MainActor (ClaudeStreamSession.TurnEnd) -> Void
    /// Called when the request that waits for the user's answer changes:
    /// with the request when one starts to wait, and with `nil` when the
    /// last one has its answer or Claude withdrew it.
    private let onWaitingRequestChange: @MainActor (ClaudeStreamSession.WaitingRequest?) -> Void
    private var reportedWaitingRequest: ClaudeStreamSession.WaitingRequest?
    /// Called when the text that Claude writes changes
    /// (`ClaudeStreamSession.PartialText`): once for each line of the
    /// stream that changed it, so the receiver sets the pace at which a
    /// view draws it. `nil` when there is no such text, and when the
    /// session stops or ends.
    private let onPartialTextChange: @MainActor (ClaudeStreamSession.PartialText?) -> Void
    private var reportedPartialTextRevision = 0
    private var hostPartialTextRevision = 0
    /// Called once when the session ends by itself, with the reason. Not
    /// called after `stop`.
    private let onEnd: @MainActor (String) -> Void
    /// Called when `messagesInTurn` changes, before the line of a new
    /// message is written.
    private let onMessagesInTurnChange: @MainActor ([MessageInTurn]) -> Void
    private let now: () -> Date
    private var isStopped = false
    private var didEnd = false
    /// The owner checked the start and let the session into the
    /// conversation; see `admit`.
    private var isAdmitted = false
    /// Why the session ended by itself, once it did.
    private(set) var endReason: String?

    /// A message that the process got and whose turn has not ended.
    struct MessageInTurn: Equatable {
        var clientRequestID: String
        /// The `uuid` of the message's line. The message's record in
        /// Claude's transcript file has it once Claude took the message.
        var messageID: String
        var text: String
        /// Claude took the message: its receipt came.
        var isTaken = false
    }

    /// The messages that the process got and whose turn has not ended, in
    /// the order they were written. A message leaves the list at the end
    /// of the turn that took it. One that Claude has not taken at a
    /// turn's end stays: Claude holds it for the next turn. If Toastty
    /// quits now, these are the messages that the quit cut off.
    private(set) var messagesInTurn: [MessageInTurn] = [] {
        didSet {
            if messagesInTurn != oldValue { onMessagesInTurnChange(messagesInTurn) }
        }
    }

    init(
        panelID: UUID,
        sessionID: String,
        requirements: ClaudeStreamSession.Requirements,
        host: (any DirectConversationSessionHost)?,
        now: @escaping () -> Date = Date.init,
        onTurnEnd: @escaping @MainActor (ClaudeStreamSession.TurnEnd) -> Void,
        onWaitingRequestChange: @escaping @MainActor (ClaudeStreamSession.WaitingRequest?) -> Void = { _ in },
        onMessagesInTurnChange: @escaping @MainActor ([MessageInTurn]) -> Void = { _ in },
        onPartialTextChange: @escaping @MainActor (ClaudeStreamSession.PartialText?) -> Void = { _ in },
        onEnd: @escaping @MainActor (String) -> Void
    ) {
        self.panelID = panelID
        self.sessionID = sessionID
        self.model = ClaudeStreamSession(requirements: requirements, at: now())
        self.host = host
        self.now = now
        self.onTurnEnd = onTurnEnd
        self.onWaitingRequestChange = onWaitingRequestChange
        self.onMessagesInTurnChange = onMessagesInTurnChange
        self.onPartialTextChange = onPartialTextChange
        self.onEnd = onEnd
    }

    /// The processes that run, so that quitting the app can end them.
    private static var runningProcesses: [ObjectIdentifier: ClaudeStreamProcess] = [:]

    /// Ends every direct session's process, for app quit. A process that
    /// outlived the app would go on with its turn with nobody to read it.
    /// The conversation is saved; the next launch goes on with it.
    static func stopAllForAppTermination() {
        for process in runningProcesses.values {
            process.terminateNow()
        }
        runningProcesses.removeAll()
    }

    var phase: ClaudeStreamSession.Phase { model.phase }
    var account: ClaudeStreamSession.Account? { model.account }

    var acceptsInput: Bool {
        isAdmitted && isStopped == false && didEnd == false && model.phase == .ready
    }

    /// Lets the session into the conversation: from now on it takes
    /// messages, and the conversation gets its state. The owner calls this
    /// after every check of the start passed. Until then no sender can
    /// reach an agent whose start may still fail.
    func admit() {
        guard isAdmitted == false, isStopped == false, didEnd == false, model.phase == .ready else { return }
        isAdmitted = true
        // The host asks for the session's state now.
        host?.attachDirectSession(self)
    }

    /// Starts the process and asks it for its account and commands. The
    /// session takes messages once `phase` is `ready`.
    func start(launch: ClaudeStreamLaunch) throws {
        let process = ClaudeStreamProcess(launch: launch) { [weak self] event in
            // In the order of the output: the main queue keeps it.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.receive(event) }
            }
        }
        try process.start()
        self.process = process
        Self.runningProcesses[ObjectIdentifier(self)] = process
        process.write(line: model.startRequestLine())
        ToasttyLog.info("Started a Claude Code process for a direct session", category: .tasks, metadata: [
            "session_id": sessionID,
            "panel_id": panelID.uuidString,
            "pid": process.processIdentifier.map(String.init) ?? "none",
            "resumes": launch.arguments.contains("--resume") ? "true" : "false",
        ])
    }

    /// Ends the process. The owner asked for it, so `onEnd` stays silent.
    func stop() {
        guard isStopped == false else { return }
        isStopped = true
        Self.runningProcesses.removeValue(forKey: ObjectIdentifier(self))
        process?.terminate()
        // No line of the process is read from here on.
        onPartialTextChange(nil)
        host?.noteDirectSessionPartialText(nil, from: self)
    }

    /// Ends the session for a reason that the owner must show.
    func fail(_ reason: String) {
        guard isStopped == false, didEnd == false else { return }
        didEnd = true
        endReason = reason
        Self.runningProcesses.removeValue(forKey: ObjectIdentifier(self))
        process?.terminate()
        onPartialTextChange(nil)
        host?.noteDirectSessionPartialText(nil, from: self)
        ToasttyLog.warning("A direct session ended", category: .tasks, metadata: [
            "session_id": sessionID,
            "reason": reason,
        ])
        onEnd(reason)
    }

    // MARK: - DirectConversationSession

    func send(text: String, clientRequestID: String, deliveryMode: RemoteMessageDeliveryMode) -> TerminalInputDeliveryResult {
        let messageID = UUID().uuidString.lowercased()
        guard acceptsInput, let process,
              let line = model.userMessageLine(
                text: text, clientRequestID: clientRequestID, deliveryMode: deliveryMode, messageID: messageID
              ) else {
            return .unavailable
        }
        // The owner hears of the message before the process can take it,
        // so that a quit in any moment after this leaves a record of it.
        messagesInTurn.append(MessageInTurn(clientRequestID: clientRequestID, messageID: messageID, text: text))
        guard process.write(line: line) else {
            messagesInTurn.removeAll { $0.messageID == messageID }
            return .unavailable
        }
        return .delivered
    }

    func interrupt() -> TerminalInputDeliveryResult {
        guard acceptsInput, let process, let line = model.interruptLine() else { return .unavailable }
        return process.write(line: line) ? .delivered : .unavailable
    }

    func answer(
        responseID: String,
        answers: [RemoteInteractionAnswer],
        answeredBy: RemoteInteractionAnswerer?
    ) -> RemoteQuestionAnswerResult {
        guard acceptsInput, let process else { return .rejected(reason: .notBound) }
        switch model.answer(responseID: responseID, answers: answers, at: now()) {
        case .notPending:
            return .rejected(reason: .notPending)
        case .invalid:
            return .rejected(reason: .invalidAnswers)
        case .submitted(let line, let observations):
            guard process.write(line: line) else { return .rejected(reason: .notBound) }
            host?.ingestDirectSessionObservations(observations.map { $0.answered(by: answeredBy) }, from: self)
            reportWaitingRequest()
            return .submitted
        }
    }

    func currentStateObservations() -> [ProviderTranscriptObservation] {
        guard acceptsInput else { return [] }
        return model.currentStateObservations(at: now())
    }

    /// Marks each message whose receipt is among `observations` as taken.
    private func noteReceipts(in observations: [ProviderTranscriptObservation]) {
        for observation in observations {
            guard case .transcript(.userMessage(let payload)) = observation.payload,
                  let clientRequestID = payload.clientRequestID,
                  let index = messagesInTurn.firstIndex(where: { $0.clientRequestID == clientRequestID && $0.isTaken == false })
            else { continue }
            messagesInTurn[index].isTaken = true
        }
    }

    private func reportWaitingRequest() {
        let waiting = model.waitingRequest
        guard waiting != reportedWaitingRequest else { return }
        reportedWaitingRequest = waiting
        onWaitingRequestChange(waiting)
    }

    /// After the observations of the same line went to the host: the
    /// receiver then knows of the text's transcript rows before the
    /// conversation's readers hear of them.
    private func reportPartialText() {
        guard model.partialTextRevision != reportedPartialTextRevision else { return }
        reportedPartialTextRevision = model.partialTextRevision
        // Before the owner admits the session, the conversation gets no
        // row from it, so no row could take the text's place.
        onPartialTextChange(isAdmitted ? model.partialText : nil)
    }

    /// Before the observations of the same line go to the host; see
    /// `DirectConversationSessionHost.noteDirectSessionPartialText`.
    private func reportPartialTextToHost() {
        guard model.partialTextRevision != hostPartialTextRevision else { return }
        hostPartialTextRevision = model.partialTextRevision
        host?.noteDirectSessionPartialText(isAdmitted ? model.partialText : nil, from: self)
    }

    // MARK: - The process

    private func receive(_ event: ClaudeStreamProcess.Event) {
        guard didEnd == false else { return }
        switch event {
        case .line(let line):
            guard isStopped == false else { return }
            let outputs = model.receive(line: line, at: now())
            reportPartialTextToHost()
            for output in outputs {
                switch output {
                case .observations(let observations):
                    noteReceipts(in: observations)
                    // Before the owner admits the session there is only its
                    // open prompt to report, and `admit` gives that.
                    if isAdmitted {
                        host?.ingestDirectSessionObservations(observations, from: self)
                    }
                case .ready(let account):
                    ToasttyLog.info("A direct session takes messages", category: .tasks, metadata: [
                        "session_id": sessionID,
                        "plan": account.subscriptionType ?? "none",
                        "claude_code_version": account.claudeCodeVersion ?? "unknown",
                        "permission_mode": account.permissionMode ?? "unknown",
                    ])
                case .turnEnded(let end):
                    messagesInTurn.removeAll { $0.isTaken || end.clientRequestIDs.contains($0.clientRequestID) }
                    onTurnEnd(end)
                case .write(let line):
                    process?.write(line: line)
                case .failed(let reason):
                    fail(reason)
                    return
                }
            }
            reportWaitingRequest()
            reportPartialText()
        case .exited(let status, let errorOutput):
            Self.runningProcesses.removeValue(forKey: ObjectIdentifier(self))
            guard isStopped == false else { return }
            didEnd = true
            // Text that Claude Code wrote as no message is in no transcript.
            onPartialTextChange(nil)
            host?.noteDirectSessionPartialText(nil, from: self)
            let detail = errorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: "\n").suffix(3).joined(separator: " ")
            let reason = "Claude Code ended (status \(status))" + (detail.isEmpty ? "." : ": \(detail)")
            endReason = reason
            ToasttyLog.warning("A direct session's process ended", category: .tasks, metadata: [
                "session_id": sessionID,
                "status": String(status),
            ])
            onEnd(reason)
        }
    }
}
