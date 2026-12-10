import CoreState
import Foundation
import RemoteProtocol
import Testing
@testable import ToasttyApp

/// Direct-session starts, sign-in and terminal handoff. The controller runs
/// an `AgentDirectSession` against a provider stand-in. The tests give the
/// start report of Claude Code's hooks themselves.
@MainActor
struct CoordinatorTerminalHandoffTests {
    private static let standInStart = #"""
    #!/bin/sh
    directory=$(dirname "$0")
    printf '%s\n' "$*" >> "$directory/starts"
    if [ -f "$directory/hold-start" ]; then
      for i in $(seq 1 200); do
        [ -f "$directory/hold-start" ] || break
        sleep 0.05
      done
    fi
    if [ -f "$directory/fail-start" ]; then
      echo "The fixture refused the start" >&2
      exit 23
    fi
    """#

    /// Answers Toastty's start request with a Claude plan when the file
    /// `signed-in` is beside the script, and with no plan otherwise. A
    /// message starts a turn that does not end. When the file is gone by
    /// then, Claude Code refuses the message as it does after a sign-out.
    /// Each start adds its arguments to the file `starts`. With the file
    /// `exits`, the process ends at once; with the file `silent`, it never
    /// answers the start request.
    static let claudeStandIn = #"""
    \#(standInStart)
    if [ -f "$directory/exits" ]; then exit 1; fi
    while IFS= read -r line; do
      case "$line" in
        *'"subtype":"initialize"'*)
          if [ -f "$directory/silent" ]; then continue; fi
          id=$(printf '%s' "$line" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
          if [ -f "$directory/signed-in" ]; then account='{"subscriptionType":"Claude Max"}'; else account='{"tokenSource":"none"}'; fi
          printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{"account":%s,"commands":[{"name":"toastty-coordinator"}]}}}\n' "$id" "$account"
          ;;
        *'"type":"user"'*)
          printf '{"type":"system","subtype":"init","session_id":"native-direct","apiKeySource":"none"}\n'
          id=$(printf '%s' "$line" | sed -n 's/.*"uuid":"\([^"]*\)".*/\1/p')
          if [ -f "$directory/access-denied" ]; then
            message='Failed to authenticate. API Error: 403 Access denied'
            status=403
          elif [ ! -f "$directory/signed-in" ]; then
            message='Not logged in · Please run /login'
            status=null
          else
            continue
          fi
          printf '{"type":"assistant","message":{"id":"refused","model":"<synthetic>","role":"assistant","content":[{"type":"text","text":"%s"}]},"parent_tool_use_id":null,"session_id":"native-direct","error":"authentication_failed","is_api_error_message":true,"user_message_uuid":"%s","api_error_status":%s}\n' "$message" "$id" "$status"
          printf '{"type":"result","subtype":"success","is_error":true,"session_id":"native-direct","terminal_reason":"api_error","user_message_uuid":"%s","api_error_status":%s}\n' "$id" "$status"
          ;;
      esac
    done
    """#

    /// Stands in for `codex app-server` 0.172.0, with the lines that it
    /// writes for the requests of Toastty's driver. Its account is a
    /// ChatGPT plan when the file `signed-in` is beside the script, and
    /// none otherwise. A turn stays open by default. The `complete-turn`
    /// marker makes it complete. With no sign-in, the stand-in can refuse
    /// the turn as Codex does when it cannot refresh its sign-in. Each
    /// start writes its arguments to `starts`, and each conversation
    /// request writes its method to `threads`.
    static let codexStandIn = #"""
    \#(standInStart)
    thread=codex-thread
    rollout="$directory/rollout-$thread.jsonl"
    while IFS= read -r line; do
      id=$(printf '%s' "$line" | sed -n 's/^{"id":\([0-9]*\),.*/\1/p')
      case "$line" in
        *'"method":"initialize"'*)
          printf '{"id":%s,"result":{"codexHome":"%s"}}\n' "$id" "$directory"
          ;;
        *'"method":"account/read"'*)
          if [ -f "$directory/signed-in" ]; then
            printf '{"id":%s,"result":{"account":{"type":"chatgpt","planType":"pro"},"requiresOpenaiAuth":true}}\n' "$id"
          else
            printf '{"id":%s,"result":{"account":null,"userId":null,"requiresOpenaiAuth":true,"workspaceRouting":null}}\n' "$id"
          fi
          ;;
        *'"method":"skills/list"'*)
          printf '{"id":%s,"result":{"data":[{"cwd":"%s","skills":[{"name":"toastty-coordinator","enabled":true}],"errors":[]}]}}\n' "$id" "$directory"
          ;;
        *'"method":"thread/start"'*|*'"method":"thread/resume"'*)
          printf '%s\n' "$line" | sed -n 's/.*"method":"\(thread\/[a-z]*\)".*/\1/p' >> "$directory/threads"
          [ -f "$rollout" ] || printf '{}\n' > "$rollout"
          printf '{"id":%s,"result":{"thread":{"id":"%s","path":"%s","cliVersion":"0.172.0","status":{"type":"idle"},"turns":[]},"model":"gpt-6.2-sol","modelProvider":"openai","approvalPolicy":"on-request"}}\n' "$id" "$thread" "$rollout"
          ;;
        *'"method":"turn/start"'*)
          printf '{"id":%s,"result":{"turn":{"id":"turn-1","items":[],"status":"inProgress","error":null}}}\n' "$id"
          printf '{"method":"turn/started","params":{"threadId":"%s","turn":{"id":"turn-1","items":[],"status":"inProgress","error":null}}}\n' "$thread"
          client=$(printf '%s' "$line" | sed -n 's/.*"clientUserMessageId":"\([^"]*\)".*/\1/p')
          if [ -f "$directory/complete-turn" ]; then
            printf '{"method":"item/completed","params":{"threadId":"%s","turnId":"turn-1","item":{"type":"userMessage","id":"item-1","clientId":"%s","content":[{"type":"text","text":"completed","text_elements":[]}]}}}\n' "$thread" "$client"
            printf '{"method":"turn/completed","params":{"threadId":"%s","turn":{"id":"turn-1","items":[],"status":"completed","error":null}}}\n' "$thread"
          elif [ ! -f "$directory/signed-in" ]; then
            printf '{"method":"item/completed","params":{"threadId":"%s","turnId":"turn-1","item":{"type":"userMessage","id":"item-1","clientId":"%s","content":[{"type":"text","text":"refused","text_elements":[]}]}}}\n' "$thread" "$client"
            error='{"message":"Your access token could not be refreshed. Please log out and sign in again.","codexErrorInfo":"unauthorized","additionalDetails":null,"misalignment":null}'
            printf '{"method":"error","params":{"error":%s,"willRetry":false,"threadId":"%s","turnId":"turn-1"}}\n' "$error" "$thread"
            printf '{"method":"turn/completed","params":{"threadId":"%s","turn":{"id":"turn-1","items":[],"status":"failed","error":%s}}}\n' "$thread" "$error"
          fi
          ;;
      esac
    done
    """#

    @MainActor
    final class Host: DirectConversationSessionHost {
        private(set) var attached: [any DirectConversationSession] = []

        func attachDirectSession(_ session: any DirectConversationSession) {
            if attached.contains(where: { $0 === session }) == false { attached.append(session) }
        }

        func detachDirectSession(_ session: any DirectConversationSession) {
            attached.removeAll { $0 === session }
        }

        func ingestDirectSessionObservations(
            _ observations: [ProviderTranscriptObservation],
            from session: any DirectConversationSession
        ) {}

        func noteDirectSessionPartialText(
            _ text: DirectSessionPartialText?,
            from session: any DirectConversationSession
        ) {}
    }

    @MainActor
    final class Fixture {
        let base: CoordinatorControllerTests.Fixture
        let host = Host()
        let nativeSessionID = UUID().uuidString.lowercased()

        /// With `.codex`, the coordinator's agent is Codex, and its stand-in
        /// is `codexStandIn`.
        init(agent: AgentKind = .claude, directSessionStartTimeout: Duration = .seconds(10)) throws {
            base = try CoordinatorControllerTests.Fixture(
                directSession: true,
                directSessionStartTimeout: directSessionStartTimeout
            )
            if agent == .codex {
                base.tasks.config.coordinator = TasksConfig.Coordinator(agent: "codex")
            }
            try installStandIn(agent)
            base.controller.directSessionHost = host
        }

        func installStandIn(_ agent: AgentKind) throws {
            let script = bin.appendingPathComponent(agent.rawValue)
            let standIn = agent == .codex ? CoordinatorTerminalHandoffTests.codexStandIn : CoordinatorTerminalHandoffTests.claudeStandIn
            try Data(standIn.utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        }

        var controller: CoordinatorController { base.controller }
        var router: TestTerminalCommandRouter { base.tasks.router }
        private var bin: URL { base.tasks.root.appendingPathComponent("bin", isDirectory: true) }
        var transcript: URL { base.tasks.root.appendingPathComponent("\(nativeSessionID).jsonl") }
        var savedWorkspace: CoordinatorWorkspaceRecord? {
            CoordinatorWorkspaceRecord.load(from: base.tasks.root.appendingPathComponent("runtime-home/coordinator-workspace.json"))
        }

        func panelID() throws -> UUID {
            try #require(controller.location?.panelID)
        }

        /// The user finished the sign-in: the stand-in has a plan from now
        /// on, Claude Code's or Codex's.
        func signInToTheAgent() throws {
            try Data().write(to: bin.appendingPathComponent("signed-in"))
        }

        /// The sign-in is gone, as after a sign-out in another Claude Code
        /// or Codex.
        func signOutOfTheAgent() throws {
            try FileManager.default.removeItem(at: bin.appendingPathComponent("signed-in"))
        }

        func holdNextStart() throws {
            try Data().write(to: bin.appendingPathComponent("hold-start"))
        }

        func releaseStart() throws {
            try FileManager.default.removeItem(at: bin.appendingPathComponent("hold-start"))
        }

        func refuseStart(_ refused: Bool) throws {
            let marker = bin.appendingPathComponent("fail-start")
            if refused {
                try Data().write(to: marker)
            } else {
                try FileManager.default.removeItem(at: marker)
            }
        }

        func completeCodexTurn() throws {
            try Data().write(to: bin.appendingPathComponent("complete-turn"))
        }

        /// The method of each conversation request to Codex's stand-in,
        /// oldest first: `thread/start` or `thread/resume`.
        func codexThreadRequests() throws -> [String] {
            try String(contentsOf: bin.appendingPathComponent("threads"), encoding: .utf8)
                .split(separator: "\n").map(String.init)
        }

        func denyClaudeAccess() throws {
            try Data().write(to: bin.appendingPathComponent("access-denied"))
        }

        /// The next starts of the stand-in end at once (`exits`), or never
        /// answer the start request (`silent`), until `removeFlag`.
        func setFlag(_ name: String) throws {
            try Data().write(to: bin.appendingPathComponent(name))
        }

        func removeFlag(_ name: String) throws {
            try FileManager.default.removeItem(at: bin.appendingPathComponent(name))
        }

        func panelResumeRecord() -> ManagedAgentResumeRecord? {
            guard let location = controller.location, let panelID = location.panelID,
                  case .terminal(let terminal)? = base.store.state.workspacesByID[location.workspaceID]?
                      .panelState(for: panelID) else { return nil }
            return terminal.resumeRecord
        }

        /// The conversation that `coordinator-workspace.json` saved for
        /// the direct session.
        func savedDirectSession() -> CoordinatorWorkspaceRecord.DirectSession? {
            CoordinatorWorkspaceRecord.load(
                from: base.tasks.root.appendingPathComponent("runtime-home/coordinator-workspace.json")
            )?.directSession
        }

        /// Ends the running direct session's managed session. The
        /// controller ends its process, and the session store drops the
        /// panel's saved conversation, as a stop does.
        func stopDirectSession() async throws {
            let sessionID = try #require(controller.session?.sessionID)
            base.sessions.stopSession(sessionID: sessionID, at: Date())
            await base.waitUntil("the direct session ends") { controller.session == nil }
        }

        /// The arguments of each start of the stand-in, oldest first.
        func starts() throws -> [String] {
            try String(contentsOf: bin.appendingPathComponent("starts"), encoding: .utf8)
                .split(separator: "\n").map(String.init)
        }

        /// Gives each start of a direct session what Claude Code's hooks
        /// report: the start, and the conversation with its transcript.
        /// The app also saves that conversation on the terminal's panel.
        func reportStartsFromTheHooks() -> Task<Void, Never> {
            Task { @MainActor [self] in
                var reported: Set<String> = []
                while Task.isCancelled == false {
                    // A restart plans its session for a new terminal.
                    let panelIDs = controller.location.flatMap { base.store.state.workspacesByID[$0.workspaceID] }
                        .map { workspace in workspace.orderedTabs.flatMap(\.allPanelIDs) } ?? []
                    for panelID in panelIDs {
                        guard let session = base.sessions.sessionRegistry.activeSession(for: panelID),
                              reported.contains(session.sessionID) == false else { continue }
                        reported.insert(session.sessionID)
                        let record = ManagedAgentResumeRecord(
                            agent: .claude,
                            nativeSessionID: nativeSessionID,
                            sessionFilePath: transcript.path,
                            cwd: base.directory.path,
                            capturedAt: Date()
                        )
                        base.sessions.noteStartReportFromHook(sessionID: session.sessionID)
                        _ = base.sessions.confirmNativeSessionBinding(
                            managedSessionID: session.sessionID,
                            panelID: panelID,
                            record: record
                        )
                        _ = base.store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: record))
                    }
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
        }

        /// Starts the coordinator as a direct session that runs.
        func openAsDirectSession() async throws {
            try signInToTheAgent()
            try Data("{}\n".utf8).write(to: transcript)
            let hooks = reportStartsFromTheHooks()
            defer { hooks.cancel() }
            _ = try await controller.open()
            #expect(try base.status().agentState == .running)
            #expect(try base.status().agentIsDirectSession)
            #expect(controller.offersContinueInTerminal)
        }
    }

    // MARK: - Restart

    @Test(arguments: [AgentKind.claude, .codex], [true, false])
    func failedRestartKeepsOnlyASessionThatStillRuns(agent: AgentKind, oldSessionLosesSignIn: Bool) async throws {
        let fixture = try Fixture(agent: agent)
        try fixture.signInToTheAgent()
        try Data("{}\n".utf8).write(to: fixture.transcript)
        let hooks = agent == .claude ? fixture.reportStartsFromTheHooks() : nil
        defer { hooks?.cancel() }
        let first = try await fixture.controller.open()
        let original = try #require(fixture.host.attached.first as? AgentDirectSession)
        let panelID = try fixture.panelID()
        try fixture.holdNextStart()
        try fixture.signOutOfTheAgent()

        let restart = Task { try await fixture.controller.restart() }
        defer { restart.cancel() }
        await fixture.base.waitUntil("the replacement process to start") {
            fixture.host.attached.count == 2
        }
        try #require(fixture.host.attached.count == 2)
        if oldSessionLosesSignIn {
            #expect(original.send(text: "What needs me?", clientRequestID: "m1", deliveryMode: .prompt) == .delivered)
            await fixture.base.waitUntil("the original session to end") { original.endReason != nil }
            try #require(original.failedForMissingSignIn)
        } else if agent == .codex {
            try fixture.completeCodexTurn()
            #expect(original.send(text: "Finish this turn.", clientRequestID: "m1", deliveryMode: .prompt) == .delivered)
            #expect(fixture.savedWorkspace?.directSession?.messagesInTurn?.map(\.id) == ["m1"])
            await fixture.base.waitUntil("the original turn to complete") { original.messagesInTurn.isEmpty }
            #expect(fixture.savedWorkspace?.directSession?.messagesInTurn == nil)
        }
        try fixture.releaseStart()
        await #expect(throws: CoordinatorError.self) { try await restart.value }
        #expect(try fixture.panelID() == panelID)

        let status = try fixture.base.status()
        if oldSessionLosesSignIn {
            let sessionID = try #require(first.sessionID)
            #expect(status.agentState == .notRunning)
            #expect(status.session == nil)
            #expect(fixture.base.sessions.sessionRegistry.activeSession(sessionID: sessionID) == nil)
            #expect(fixture.host.attached.isEmpty)
            #expect(status.startFailureNeedsSignIn)
            #expect(fixture.controller.canResumeEndedAgent)
            #expect(fixture.controller.canResumeEndedAgentFromDevice == false)
            try fixture.controller.signIn()
            let command = try #require(fixture.router.sentTextByPanelID[panelID])
            #expect(command.hasSuffix(agent == .codex ? "/bin/codex login\n" : "/bin/claude auth login\n"))
        } else {
            #expect(status.agentState == .running)
            #expect(status.session?.sessionID == first.sessionID)
            #expect(fixture.host.attached.count == 1 && fixture.host.attached.first === original)
            #expect(original.acceptsInput)
            #expect(status.startFailure == nil)
            if agent == .codex {
                let session = try #require(status.session)
                // A focused, read panel stores Ready as Idle. In both
                // states the session must have recorded this turn's end.
                #expect(session.status?.kind == .ready || session.status?.kind == .idle)
                #expect(session.lastTurnEndedAt != nil)
            }
        }
    }

    @Test func resumeAfterAFailedProviderSwitchReopensTheOriginalConversation() async throws {
        let fixture = try Fixture(agent: .codex)
        try fixture.installStandIn(.claude)
        try fixture.signInToTheAgent()
        _ = try await fixture.controller.open()
        let original = try #require(fixture.host.attached.first as? AgentDirectSession)
        let originalBinding = try #require(fixture.base.sessions.nativeSessionBindingConfirmation(for: original.sessionID))

        fixture.base.tasks.config.coordinator = TasksConfig.Coordinator(agent: "claude")
        try fixture.holdNextStart()
        try fixture.refuseStart(true)
        let restart = Task { try await fixture.controller.restart() }
        defer { restart.cancel() }
        await fixture.base.waitUntil("the replacement process to start") { fixture.host.attached.count == 2 }
        try #require(fixture.host.attached.count == 2)
        original.fail("The original process ended.")
        try fixture.releaseStart()
        await #expect(throws: CoordinatorError.self) { try await restart.value }
        #expect(fixture.controller.canResumeEndedAgentFromDevice)

        try fixture.refuseStart(false)
        let resumed = await fixture.controller.perform(.resume, presentFailure: { _, reason in Issue.record("\(reason)") }).value
        #expect(resumed)
        let current = try fixture.base.session()
        #expect(current.agent == .codex)
        #expect(current.sessionID != original.sessionID)
        let binding = try #require(fixture.base.sessions.nativeSessionBindingConfirmation(for: current.sessionID))
        #expect(binding.nativeSessionID == originalBinding.nativeSessionID)
        #expect(try fixture.codexThreadRequests() == ["thread/start", "thread/resume"])
    }

    // MARK: - Sign In

    @Test func signInRunsInTheTerminalAndTheCoordinatorStartsWhenItEnds() async throws {
        let fixture = try Fixture()
        // Claude Code has no plan sign-in: the start fails before any
        // message, and the failure offers the sign-in.
        await #expect(throws: CoordinatorError.self) { try await fixture.controller.open() }
        let panelID = try fixture.panelID()
        var status = try fixture.base.status()
        #expect(status.agentState == .notRunning)
        #expect(status.startFailureNeedsSignIn)
        #expect(status.startFailure?.contains("without a Claude plan sign-in") == true)
        #expect(fixture.router.sentTextByPanelID[panelID] == nil)

        // Sign In types the sign-in command of the profile's Claude Code
        // into the terminal's shell, and shows the terminal. Toastty's
        // launcher for agent commands passes it on: it starts no session.
        try fixture.controller.signIn()
        let command = try #require(fixture.router.sentTextByPanelID[panelID])
        #expect(command.hasSuffix("/bin/claude auth login\n"))
        #expect(command.hasPrefix("TOASTTY_MANAGED_AGENT_SHIM_BYPASS=1 "))
        #expect(fixture.controller.session == nil)
        #expect(fixture.controller.showsTerminal)
        #expect(try fixture.base.status().awaitsSignIn)
        // The header's switch, as Chat, is the way back to the chat.
        #expect(fixture.controller.panelHeaderOffersModeToggle)

        // The user gives the sign-in up. The command ends, the start fails
        // for the same reason, and the failure offers the sign-in again.
        fixture.router.promptStateByPanelID[panelID] = .busy
        try await Task.sleep(for: CoordinatorController.signInPollInterval * 2)
        #expect(try fixture.base.status().awaitsSignIn)
        fixture.router.promptStateByPanelID[panelID] = .idleAtPrompt
        await fixture.base.waitUntil("the second failed start") {
            guard let status = try? fixture.base.status() else { return false }
            return status.awaitsSignIn == false && status.startFailureNeedsSignIn
        }
        status = try fixture.base.status()
        #expect(status.awaitsSignIn == false)
        #expect(status.agentState == .notRunning)
        #expect(fixture.controller.showsTerminal)

        // The user signs in. When the command ends, the coordinator starts
        // as a direct session by itself, and the chat shows again.
        let hooks = fixture.reportStartsFromTheHooks()
        defer { hooks.cancel() }
        try fixture.controller.signIn()
        fixture.router.promptStateByPanelID[panelID] = .busy
        try await Task.sleep(for: CoordinatorController.signInPollInterval * 2)
        try fixture.signInToTheAgent()
        fixture.router.promptStateByPanelID[panelID] = .idleAtPrompt
        await fixture.base.waitUntil("the start after the sign-in", timeout: .seconds(10)) {
            (try? fixture.base.status())?.agentState == .running && fixture.controller.showsTerminal == false
        }
        status = try fixture.base.status()
        #expect(status.agentIsDirectSession)
        #expect(status.startFailure == nil)
        #expect(status.awaitsSignIn == false)
        // The chat shows, and the header has no Terminal: nothing of the
        // direct session is in its terminal.
        #expect(fixture.controller.panelHeaderOffersModeToggle == false)
        // The sign-in command was the only text typed into the terminal.
        #expect(fixture.router.sendAttemptCount == 2)
    }

    @Test func signInIsRefusedWhileTheTerminalRunsACommand() async throws {
        let fixture = try Fixture()
        await #expect(throws: CoordinatorError.self) { try await fixture.controller.open() }
        let panelID = try fixture.panelID()
        // The user runs a program in the plain shell: the command would go
        // to that program.
        fixture.router.promptStateByPanelID[panelID] = .busy
        #expect(throws: CoordinatorError(CoordinatorController.busyTerminalReason)) {
            try fixture.controller.signIn()
        }
        #expect(fixture.router.sendAttemptCount == 0)
        #expect(try fixture.base.status().awaitsSignIn == false)
        #expect(try fixture.base.status().startFailureNeedsSignIn)
    }

    @Test func openDuringTheSignInStartsNothingAndKeepsTheWait() async throws {
        let fixture = try Fixture()
        await #expect(throws: CoordinatorError.self) { try await fixture.controller.open() }
        let panelID = try fixture.panelID()
        try fixture.controller.signIn()
        fixture.router.promptStateByPanelID[panelID] = .busy

        // Open Coordinator, or a click on its row, while the browser
        // sign-in runs: a start now would fail and end the wait.
        let opened = try await fixture.controller.open()
        #expect(opened.startedAgent == false)
        #expect(try fixture.base.status().awaitsSignIn)

        // The sign-in ends, and the coordinator starts.
        let hooks = fixture.reportStartsFromTheHooks()
        defer { hooks.cancel() }
        try fixture.signInToTheAgent()
        fixture.router.promptStateByPanelID[panelID] = .idleAtPrompt
        await fixture.base.waitUntil("the start after the sign-in", timeout: .seconds(10)) {
            (try? fixture.base.status())?.agentState == .running
        }
        #expect(try fixture.base.status().agentIsDirectSession)
    }

    @Test func signInAndTheStartAfterItUseClaudeWhenTheUserChoseItInPlaceOfTheConfiguredAgent() async throws {
        // tasks.toml names Codex, which is not installed. The user chose
        // Claude at the start's question.
        let fixture = try Fixture()
        fixture.base.tasks.config.coordinator = TasksConfig.Coordinator(agent: "codex")
        try fixture.base.uninstall("codex")
        await #expect(throws: CoordinatorError.self) { try await fixture.controller.open(agent: "claude") }
        let panelID = try fixture.panelID()
        #expect(try fixture.base.status().startFailureNeedsSignIn)

        try fixture.controller.signIn()
        let command = try #require(fixture.router.sentTextByPanelID[panelID])
        #expect(command.hasSuffix("/bin/claude auth login\n"))

        let hooks = fixture.reportStartsFromTheHooks()
        defer { hooks.cancel() }
        fixture.router.promptStateByPanelID[panelID] = .busy
        try await Task.sleep(for: CoordinatorController.signInPollInterval * 2)
        try fixture.signInToTheAgent()
        fixture.router.promptStateByPanelID[panelID] = .idleAtPrompt
        // The start ends after the agent runs: it waits for the hooks' report.
        await fixture.base.waitUntil("the start after the sign-in", timeout: .seconds(10)) {
            (try? fixture.base.status())?.agentState == .running && fixture.controller.isStarting == false
        }
        #expect(try fixture.base.session().agent == .claude)
        #expect(try fixture.base.status().agentIsDirectSession)

        // Continue in Terminal types Claude's launch, not Codex's.
        try Data("{}\n".utf8).write(to: fixture.transcript)
        try await fixture.controller.continueInTerminal()
        let launch = try #require(fixture.router.sentTextByPanelID[panelID])
        #expect(launch.contains("/bin/claude"))
        #expect(launch.contains("--resume \(fixture.nativeSessionID)"))
    }

    @Test func aSignInLostDuringASessionOffersSignInAndTheSameConversationGoesOn() async throws {
        let fixture = try Fixture()
        try await fixture.openAsDirectSession()
        let panelID = try fixture.panelID()
        #expect(try fixture.starts().last?.contains("--resume") == false)

        // The user signs out in another Claude Code. Claude Code refuses
        // the next message, and Toastty ends the session.
        try fixture.signOutOfTheAgent()
        let direct = try #require(fixture.host.attached.first)
        #expect(direct.send(text: "What needs me?", clientRequestID: "m1", deliveryMode: .prompt) == .delivered)
        await fixture.base.waitUntil("the end of the session", timeout: .seconds(10)) {
            (try? fixture.base.status())?.startFailureNeedsSignIn == true
        }
        let status = try fixture.base.status()
        #expect(status.agentState == .notRunning)
        #expect(status.startFailure?.contains("lost its Claude plan sign-in") == true)
        // Toastty could go on with the conversation, so the notice of an
        // ended session would offer Resume. The sign-in comes first; see
        // `theNoticeOfASessionThatEndedForALostSignInOffersSignInNotResume`.
        #expect(fixture.controller.canResumeEndedAgent)

        // Sign In, and the start after it, go on with the conversation that
        // the session had: this start is Open, not Restart.
        try fixture.controller.signIn()
        #expect(fixture.router.sentTextByPanelID[panelID]?.hasSuffix("/bin/claude auth login\n") == true)
        fixture.router.promptStateByPanelID[panelID] = .busy
        try await Task.sleep(for: CoordinatorController.signInPollInterval * 2)
        let hooks = fixture.reportStartsFromTheHooks()
        defer { hooks.cancel() }
        try fixture.signInToTheAgent()
        fixture.router.promptStateByPanelID[panelID] = .idleAtPrompt
        await fixture.base.waitUntil("the start after the sign-in", timeout: .seconds(10)) {
            (try? fixture.base.status())?.agentState == .running && fixture.controller.isStarting == false
        }
        #expect(try fixture.base.status().agentIsDirectSession)
        #expect(try fixture.starts().last?.contains("--resume \(fixture.nativeSessionID)") == true)
    }

    /// Codex as the coordinator: a start without a sign-in, and a sign-in
    /// lost while the session runs, offer Sign In, which types
    /// `codex login`. The start after it goes on with the same
    /// conversation.
    @Test func aCodexCoordinatorWithoutItsSignInOffersCodexsSignIn() async throws {
        let fixture = try Fixture(agent: .codex)
        await #expect(throws: CoordinatorError.self) { try await fixture.controller.open() }
        let panelID = try fixture.panelID()
        var status = try fixture.base.status()
        #expect(status.agentState == .notRunning)
        #expect(status.startFailureNeedsSignIn)
        #expect(status.startFailure?.contains("without a ChatGPT plan sign-in") == true)

        // Sign In types Codex's sign-in, not Claude's.
        try fixture.controller.signIn()
        let command = try #require(fixture.router.sentTextByPanelID[panelID])
        #expect(command.hasSuffix("/bin/codex login\n"))
        #expect(command.hasPrefix("TOASTTY_MANAGED_AGENT_SHIM_BYPASS=1 "))
        #expect(try fixture.base.status().awaitsSignIn)
        fixture.router.promptStateByPanelID[panelID] = .busy
        try await Task.sleep(for: CoordinatorController.signInPollInterval * 2)
        try fixture.signInToTheAgent()
        fixture.router.promptStateByPanelID[panelID] = .idleAtPrompt
        await fixture.base.waitUntil("the start after the sign-in", timeout: .seconds(10)) {
            (try? fixture.base.status())?.agentState == .running && fixture.controller.isStarting == false
        }
        #expect(try fixture.base.session().agent == .codex)
        #expect(try fixture.base.status().agentIsDirectSession)
        #expect(try fixture.codexThreadRequests() == ["thread/start"])

        // The sign-in is gone. Codex refuses the next turn, and Toastty
        // ends the session and offers Sign In, not Resume.
        try fixture.signOutOfTheAgent()
        let direct = try #require(fixture.host.attached.first)
        #expect(direct.send(text: "What needs me?", clientRequestID: "m1", deliveryMode: .prompt) == .delivered)
        await fixture.base.waitUntil("the end of the session", timeout: .seconds(10)) {
            (try? fixture.base.status())?.startFailureNeedsSignIn == true
        }
        status = try fixture.base.status()
        #expect(status.agentState == .notRunning)
        #expect(status.startFailure?.contains("lost its ChatGPT plan sign-in") == true)
        #expect(fixture.controller.canResumeEndedAgent)
        #expect(fixture.controller.canResumeEndedAgentFromDevice == false)

        // Sign In, and the start after it, go on with the conversation.
        try fixture.controller.signIn()
        #expect(fixture.router.sentTextByPanelID[panelID]?.hasSuffix("/bin/codex login\n") == true)
        fixture.router.promptStateByPanelID[panelID] = .busy
        try await Task.sleep(for: CoordinatorController.signInPollInterval * 2)
        try fixture.signInToTheAgent()
        fixture.router.promptStateByPanelID[panelID] = .idleAtPrompt
        await fixture.base.waitUntil("the start after the second sign-in", timeout: .seconds(10)) {
            (try? fixture.base.status())?.agentState == .running && fixture.controller.isStarting == false
        }
        #expect(try fixture.base.session().agent == .codex)
        #expect(try fixture.codexThreadRequests() == ["thread/start", "thread/resume"])
    }

    @Test func accessDenialOffersResumeOfTheSameConversationWithoutSignIn() async throws {
        let fixture = try Fixture()
        try await fixture.openAsDirectSession()
        try fixture.denyClaudeAccess()
        let direct = try #require(fixture.host.attached.first)
        #expect(direct.send(text: "Check the tasks", clientRequestID: "original", deliveryMode: .prompt) == .delivered)
        #expect(direct.send(text: "Also check CI", clientRequestID: "later", deliveryMode: .steer) == .delivered)
        await fixture.base.waitUntil("the access denial ends the session", timeout: .seconds(10)) {
            (try? fixture.base.status())?.agentState == .notRunning
        }
        let status = try fixture.base.status()
        #expect(status.startFailure?.contains("HTTP 403") == true)
        #expect(!status.startFailureNeedsSignIn)
        #expect(fixture.controller.canResumeEndedAgent)

        let hooks = fixture.reportStartsFromTheHooks()
        defer { hooks.cancel() }
        _ = try await fixture.controller.open()
        #expect(try fixture.base.status().agentIsDirectSession)
        #expect(try fixture.starts().last?.contains("--resume \(fixture.nativeSessionID)") == true)
        #expect(fixture.controller.pausedEntries.map(\.text) == ["Also check CI"])
        #expect(fixture.controller.pausedEntries.first?.originalID == "later")
        #expect(fixture.router.sendAttemptCount == 0)
    }

    /// A direct session that ends by itself has a notice with Resume when
    /// Toastty saved its conversation. When it ended because Claude Code
    /// has no sign-in, a Resume would fail for the same reason, so the
    /// notice offers Sign In. The chat keeps the conversation's rows.
    @Test func theNoticeOfASessionThatEndedForALostSignInOffersSignInNotResume() async throws {
        let fixture = try CoordinatorChatFixture(
            savesWorkspaceRecord: true, agent: .claude, initialUserMessages: ["Check the open pull requests"]
        )
        defer { fixture.tearDown() }
        try CoordinatorWorkspaceRecord(
            workspaceID: try #require(fixture.store.state.coordinatorWorkspaceID),
            panelID: fixture.panelID,
            directSession: .init(
                nativeSessionID: "native-direct",
                transcriptPath: fixture.conversations.resumeRecord.sessionFilePath,
                scopedWorkspaceIDs: nil
            )
        ).save(to: try #require(fixture.workspaceFileURL))
        fixture.relaunch()
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the conversation's rows") { fixture.chat.presentation.rows.isEmpty == false }
        let conversations = fixture.conversations
        let session = DirectSessionStandIn(
            panelID: fixture.panelID, sessionID: conversations.sessionID, service: conversations.service
        )
        conversations.service.attachDirectSession(session)
        conversations.sessionRuntimeStore.markDirectSession(sessionID: conversations.sessionID)
        let rows = fixture.chat.presentation.rows
        #expect(conversations.store.send(.updateTerminalPanelResumeRecord(panelID: fixture.panelID, resumeRecord: nil)))

        // What the end of the process for a lost sign-in does.
        let reason = "Claude Code lost its Claude plan sign-in."
        fixture.controller.noteDirectSessionEndedForTesting(reason: reason, needsSignIn: true)
        conversations.service.detachDirectSession(session)
        conversations.sessionRuntimeStore.stopSession(sessionID: conversations.sessionID, at: Date())
        try await fixture.waitUntil("the agent's end") { fixture.controller.status?.agentState == .notRunning }
        try await fixture.waitUntil("the chat without the conversation") { fixture.chat.summary == nil }

        #expect(fixture.controller.canResumeEndedAgent)
        #expect(fixture.chat.notice == .agentNeedsSignIn(reason: reason))
        #expect(fixture.chat.presentation.rows == rows)
    }

    @Test func aRestartEndsTheWaitForTheSignIn() async throws {
        let fixture = try Fixture()
        await #expect(throws: CoordinatorError.self) { try await fixture.controller.open() }
        let panelID = try fixture.panelID()
        try fixture.controller.signIn()
        fixture.router.promptStateByPanelID[panelID] = .busy
        #expect(try fixture.base.status().awaitsSignIn)

        // The user signs in and restarts by hand while the command runs.
        try fixture.signInToTheAgent()
        let hooks = fixture.reportStartsFromTheHooks()
        defer { hooks.cancel() }
        _ = try await fixture.controller.restart()
        let sessionID = try fixture.base.session().sessionID
        #expect(try fixture.base.status().agentIsDirectSession)
        // The end of the command starts nothing more.
        fixture.router.promptStateByPanelID[panelID] = .idleAtPrompt
        try await Task.sleep(for: CoordinatorController.signInPollInterval * 4)
        #expect(try fixture.base.session().sessionID == sessionID)
        #expect(try fixture.base.status().awaitsSignIn == false)
    }

    // MARK: - Continue in Terminal

    @Test func continueInTerminalResumesTheSameConversationInTheTerminal() async throws {
        let fixture = try Fixture()
        try await fixture.openAsDirectSession()
        let panelID = try fixture.panelID()
        let directSession = try fixture.base.session()
        let directSessionID = directSession.sessionID
        #expect(fixture.router.sendAttemptCount == 0)
        // The recovery after a quota types into the agent's terminal: a
        // direct session's agent does not run there.
        #expect(fixture.controller.claudeRecoveryHold(directSession) == .requiresTerminal)
        // The header has no Terminal while the direct session runs: Continue
        // in Terminal, in the "…" menu, is the way to the terminal.
        #expect(fixture.controller.panelHeaderOffersModeToggle == false)

        try await fixture.controller.continueInTerminal()

        // The terminal got the launch that resumes the conversation, as an
        // interactive Claude Code: no stream-json arguments.
        let command = try #require(fixture.router.sentTextByPanelID[panelID])
        #expect(command.contains("/bin/claude"))
        #expect(command.contains("--resume \(fixture.nativeSessionID)"))
        #expect(command.contains("stream-json") == false)
        // The agent in the terminal is a new managed session, and no
        // direct session.
        let session = try fixture.base.session()
        #expect(session.sessionID != directSessionID)
        #expect(session.panelID == panelID)
        #expect(try fixture.base.status().agentIsDirectSession == false)
        #expect(fixture.controller.offersContinueInTerminal == false)
        #expect(fixture.host.attached.isEmpty)
        #expect(fixture.controller.showsTerminal)
        // Claude Code runs in the terminal: the header has Chat, and then
        // Terminal again while the chat shows.
        #expect(fixture.controller.panelHeaderOffersModeToggle)
        fixture.controller.showsTerminal = false
        #expect(fixture.controller.panelHeaderOffersModeToggle)
        // The way back: with the setting still on, the next launch goes
        // on with this conversation as a direct session.
        #expect(fixture.controller.resumesAsDirectSession(panelID: panelID))
        // The agent runs in the terminal now, so that recovery applies.
        #expect(fixture.controller.claudeRecoveryHold(session) != .requiresTerminal)

        // Or the user ends the Claude Code in the terminal. Its end is the
        // end of a terminal agent: the notice offers Resume, which goes on
        // with the same conversation as a direct session.
        let hooks = fixture.reportStartsFromTheHooks()
        defer { hooks.cancel() }
        try await Task.sleep(for: .milliseconds(100))
        fixture.base.sessions.stopSession(sessionID: session.sessionID, at: Date())
        await fixture.base.waitUntil("the end of the terminal's agent", timeout: .seconds(5)) {
            fixture.controller.canResumeEndedAgent
        }
        #expect(fixture.controller.endedAgentName == "Claude Code")
        let startsBefore = try fixture.starts().count
        _ = try await fixture.controller.open()
        await fixture.base.waitUntil("the direct session's start", timeout: .seconds(10)) {
            (try? fixture.base.status())?.agentIsDirectSession == true && fixture.controller.isStarting == false
        }
        #expect(try fixture.base.status().agentState == .running)
        #expect(fixture.controller.panelHeaderOffersModeToggle == false)
        let resumed = try #require(fixture.starts().dropFirst(startsBefore).last)
        #expect(resumed.contains("--resume \(fixture.nativeSessionID)"))
        #expect(resumed.contains("stream-json"))
    }

    @Test func continueInTerminalIsRefusedWhileATurnRuns() async throws {
        let fixture = try Fixture()
        try await fixture.openAsDirectSession()
        let panelID = try fixture.panelID()
        let direct = try #require(fixture.host.attached.first)
        #expect(direct.send(text: "Work on this", clientRequestID: "m1", deliveryMode: .prompt) == .delivered)
        // Claude Code reports the turn.
        await fixture.base.waitUntil("the running turn") {
            direct.currentStateObservations().contains { observation in
                if case .turnStarted = observation.payload { return true }
                return false
            }
        }

        await #expect(throws: CoordinatorError.self) { try await fixture.controller.continueInTerminal() }

        // Nothing changed: the direct session runs, and nothing was typed.
        #expect(fixture.router.sendAttemptCount == 0)
        #expect(fixture.controller.offersContinueInTerminal)
        #expect(try fixture.base.status().agentIsDirectSession)
        #expect(fixture.host.attached.count == 1)
        #expect(fixture.router.sentTextByPanelID[panelID] == nil)
    }

    @Test func continueInTerminalIsRefusedWhileTheTerminalRunsACommand() async throws {
        let fixture = try Fixture()
        try await fixture.openAsDirectSession()
        let panelID = try fixture.panelID()
        fixture.router.promptStateByPanelID[panelID] = .busy

        await #expect(throws: CoordinatorError(CoordinatorController.busyTerminalReason)) {
            try await fixture.controller.continueInTerminal()
        }

        // The direct session was not ended for a launch that cannot be typed.
        // The terminal shows, so that the user can end its command: the
        // header of the chat has no Terminal button.
        #expect(fixture.controller.showsTerminal)
        #expect(fixture.controller.panelHeaderOffersModeToggle)
        #expect(fixture.controller.offersContinueInTerminal)
        #expect(fixture.host.attached.count == 1)
        #expect(fixture.router.sendAttemptCount == 0)
    }

    // MARK: - A failed start keeps the saved conversation

    enum StartFailure: String, CaseIterable {
        /// Claude Code never answers the start request.
        case timeout
        /// Claude Code has no plan sign-in: a check fails.
        case failedCheck
        /// The process ends before it answers.
        case processEnds
    }

    /// As after a relaunch: no agent runs, the terminal's panel names the
    /// direct session's conversation, and the start that resumes it fails.
    /// The panel keeps that conversation, so the next start, direct or in
    /// the terminal, goes on with it.
    @Test(arguments: StartFailure.allCases)
    func aDirectStartThatFailsKeepsThePanelsSavedConversation(_ failure: StartFailure) async throws {
        let fixture = try Fixture(directSessionStartTimeout: .seconds(1))
        try await fixture.openAsDirectSession()
        let panelID = try fixture.panelID()
        let saved = try #require(fixture.panelResumeRecord())
        #expect(saved.nativeSessionID == fixture.nativeSessionID)
        try await fixture.stopDirectSession()
        // The layout that the quit app saved still has the conversation.
        try #require(fixture.base.store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: saved)))
        #expect(fixture.controller.resumesAsDirectSession(panelID: panelID))

        switch failure {
        case .timeout: try fixture.setFlag("silent")
        case .failedCheck: try fixture.signOutOfTheAgent()
        case .processEnds: try fixture.setFlag("exits")
        }
        let startsBefore = try fixture.starts().count
        await #expect(throws: CoordinatorError.self) { try await fixture.controller.open() }
        let failed = try #require(fixture.starts().dropFirst(startsBefore).last)
        #expect(failed.contains("--resume \(fixture.nativeSessionID)"))
        #expect(try fixture.base.status().agentState == .notRunning)

        // The panel's conversation is the one from before the start.
        #expect(fixture.panelResumeRecord() == saved)
        #expect(fixture.controller.resumesAsDirectSession(panelID: panelID))
        #expect(fixture.savedDirectSession()?.nativeSessionID == fixture.nativeSessionID)

        // The next start goes on with it.
        switch failure {
        case .timeout: try fixture.removeFlag("silent")
        case .failedCheck: try fixture.signInToTheAgent()
        case .processEnds: try fixture.removeFlag("exits")
        }
        let hooks = fixture.reportStartsFromTheHooks()
        defer { hooks.cancel() }
        _ = try await fixture.controller.open()
        #expect(try fixture.base.status().agentState == .running)
        #expect(try fixture.base.status().agentIsDirectSession)
        let resumed = try #require(fixture.starts().last)
        #expect(resumed.contains("--resume \(fixture.nativeSessionID)"))
        #expect(fixture.controller.hasNewConversation == false)
    }

    /// A failed direct start, then the user turns the setting off: Open
    /// resumes the same conversation in the terminal.
    @Test func aTerminalStartAfterAFailedDirectStartResumesTheSavedConversation() async throws {
        let fixture = try Fixture(directSessionStartTimeout: .seconds(1))
        try await fixture.openAsDirectSession()
        let panelID = try fixture.panelID()
        let saved = try #require(fixture.panelResumeRecord())
        try await fixture.stopDirectSession()
        try #require(fixture.base.store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: saved)))
        try fixture.setFlag("silent")
        await #expect(throws: CoordinatorError.self) { try await fixture.controller.open() }

        fixture.base.directSessionSetting.isOn = false
        _ = try await fixture.controller.open()
        let command = try #require(fixture.router.sentTextByPanelID[panelID])
        #expect(command.contains("/bin/claude"))
        #expect(command.contains("--resume \(fixture.nativeSessionID)"))
        #expect(command.contains("stream-json") == false)
        #expect(try fixture.base.status().agentIsDirectSession == false)
        #expect(fixture.controller.hasNewConversation == false)
    }

    /// A Restart that fails in the same terminal leaves the panel's
    /// conversation, and the ID that a paired phone knows it by. Its plan
    /// for a new conversation dropped both.
    @Test func aRestartThatFailsKeepsThePanelsConversationAndItsPhoneID() async throws {
        let fixture = try Fixture(directSessionStartTimeout: .seconds(1))
        try await fixture.openAsDirectSession()
        let panelID = try fixture.panelID()
        let saved = try #require(fixture.panelResumeRecord())
        try await fixture.stopDirectSession()
        try #require(fixture.base.store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: saved)))
        let phoneID = RemoteConversationID(rawValue: UUID())
        try #require(fixture.base.store.send(.updateTerminalPanelRemoteConversationID(
            panelID: panelID, remoteConversationID: phoneID
        )))
        try fixture.setFlag("silent")

        await #expect(throws: CoordinatorError.self) { try await fixture.controller.restart() }
        #expect(try fixture.panelID() == panelID)
        #expect(try fixture.starts().last?.contains("--resume") == false)
        #expect(fixture.panelResumeRecord() == saved)
        let location = try #require(fixture.controller.location)
        guard case .terminal(let terminal)? = fixture.base.store.state.workspacesByID[location.workspaceID]?
            .panelState(for: panelID) else {
            Issue.record("The coordinator's terminal is gone")
            return
        }
        #expect(terminal.remoteConversationID == phoneID)
    }

    /// A start that fails for the sign-in, then Sign In: the end of the
    /// sign-in command drops the panel's record, as the end of any command
    /// does. The start after the sign-in goes on with the panel's
    /// conversation, here one that ran only in the terminal, and not with
    /// the direct session's older one.
    @Test func theStartAfterASignInGoesOnWithThePanelsConversation() async throws {
        let fixture = try Fixture()
        try await fixture.openAsDirectSession()
        let panelID = try fixture.panelID()
        try await fixture.stopDirectSession()
        let terminalTranscript = fixture.base.tasks.root.appendingPathComponent("terminal-conversation.jsonl")
        try Data("{}\n".utf8).write(to: terminalTranscript)
        let saved = ManagedAgentResumeRecord(
            agent: .claude,
            nativeSessionID: UUID().uuidString.lowercased(),
            sessionFilePath: terminalTranscript.path,
            cwd: fixture.base.directory.path,
            capturedAt: Date()
        )
        try #require(fixture.base.store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: saved)))
        try fixture.signOutOfTheAgent()
        await #expect(throws: CoordinatorError.self) { try await fixture.controller.open() }
        #expect(try fixture.base.status().startFailureNeedsSignIn)
        #expect(fixture.panelResumeRecord() == saved)

        try fixture.controller.signIn()
        fixture.router.promptStateByPanelID[panelID] = .busy
        try await Task.sleep(for: CoordinatorController.signInPollInterval * 2)
        try fixture.signInToTheAgent()
        // The command ends.
        try #require(fixture.base.store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: nil)))
        let hooks = fixture.reportStartsFromTheHooks()
        defer { hooks.cancel() }
        let startsBefore = try fixture.starts().count
        fixture.router.promptStateByPanelID[panelID] = .idleAtPrompt
        await fixture.base.waitUntil("the start after the sign-in", timeout: .seconds(10)) {
            (try? fixture.base.status())?.agentState == .running && fixture.controller.isStarting == false
        }
        #expect(try fixture.base.status().agentIsDirectSession)
        let resumed = try #require(fixture.starts().dropFirst(startsBefore).last)
        #expect(resumed.contains("--resume \(saved.nativeSessionID)"), "\(resumed)")
    }

    // MARK: - Open in the terminal after the panel lost the conversation

    /// A runtime home that a failed direct start damaged: the panel has no
    /// saved conversation, and `coordinator-workspace.json` still has the
    /// direct session's. With the setting off, Open resumes it in the
    /// terminal. Restart starts a new conversation.
    @Test(arguments: [false, true])
    func openInTheTerminalResumesTheSavedDirectConversation(restarts: Bool) async throws {
        let fixture = try Fixture()
        try await fixture.openAsDirectSession()
        let panelID = try fixture.panelID()
        try await fixture.stopDirectSession()
        #expect(fixture.panelResumeRecord() == nil)
        #expect(fixture.savedDirectSession()?.nativeSessionID == fixture.nativeSessionID)

        fixture.base.directSessionSetting.isOn = false
        #expect(fixture.controller.resumesAsDirectSession(panelID: panelID) == false)
        let result = restarts ? try await fixture.controller.restart() : try await fixture.controller.open()
        #expect(result.startedAgent)
        let typedPanelID = try #require(result.location.panelID)
        let command = try #require(fixture.router.sentTextByPanelID[typedPanelID])
        #expect(command.contains("/bin/claude"))
        #expect(command.contains("stream-json") == false)
        #expect(try fixture.base.status().agentIsDirectSession == false)
        if restarts {
            #expect(command.contains("--resume") == false, "\(command)")
            #expect(fixture.controller.hasNewConversation)
        } else {
            #expect(command.contains("--resume \(fixture.nativeSessionID)"), "\(command)")
            #expect(fixture.controller.hasNewConversation == false)
            // The conversation runs in the terminal now: its panel has it,
            // and the direct session's record is gone.
            #expect(fixture.panelResumeRecord()?.nativeSessionID == fixture.nativeSessionID)
        }
        #expect(fixture.savedDirectSession() == nil)
    }

    /// Open in the terminal does not take a saved direct conversation
    /// whose transcript is gone: it starts a new one.
    @Test func openInTheTerminalStartsANewConversationWhenTheSavedTranscriptIsGone() async throws {
        let fixture = try Fixture()
        try await fixture.openAsDirectSession()
        let panelID = try fixture.panelID()
        try await fixture.stopDirectSession()
        try FileManager.default.removeItem(at: fixture.transcript)

        fixture.base.directSessionSetting.isOn = false
        _ = try await fixture.controller.open()
        let command = try #require(fixture.router.sentTextByPanelID[panelID])
        #expect(command.contains("--resume") == false, "\(command)")
        #expect(fixture.controller.hasNewConversation)
    }
}
