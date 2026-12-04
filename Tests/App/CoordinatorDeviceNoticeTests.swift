@testable import ToasttyApp
@testable import CoreState
import Foundation
import RemoteProtocol
import Testing

/// What a paired device's chat says about the coordinator's direct session
/// after a quit, and what it can do about it: the turn that was cut off, a
/// message that the coordinator never took, an agent that ended by itself
/// (also in the coordinator's terminal), and a device's own waiting
/// message. Through the gateway's own request
/// handler, with the real controller, chat and `RemoteAccessService`.
@Suite(.serialized)
struct CoordinatorDeviceNoticeTests {
    private static let start = #"{"type":"system","subtype":"init","session_id":"native-direct","apiKeySource":"none"}"#

    // MARK: - The cut-off turn and the untaken message

    /// How the user ends the cut-off turn's notice from a device.
    enum NoticeEnd: CaseIterable {
        case dismiss, sendAgain, newMessage

        var action: RemoteConversationQueueAction {
            self == .sendAgain ? .coordinatorSendCutOffAgain : .coordinatorDismissCutOff
        }
    }

    /// After a relaunch, a device reads the cut-off turn with the queue,
    /// and the held message that Claude never took carries its mark. Send
    /// Again and Dismiss from the device do what the Mac chat's buttons do,
    /// and the Mac's notice goes with them. So does a new message from the
    /// device, as one from the Mac's chat. A tap on a notice that the Mac
    /// no longer shows changes nothing.
    @MainActor
    @Test(arguments: NoticeEnd.allCases)
    func aDeviceReadsTheCutOffTurnAndActsOnIt(end: NoticeEnd) async throws {
        let action = end.action
        let fixture = try CoordinatorChatFixture(
            pairsNativeDevice: true, savesQueue: true, savesWorkspaceRecord: true, agent: .claude
        )
        defer { fixture.tearDown() }
        let conversations = fixture.conversations
        conversations.enableGateway()
        let recordFile = try #require(fixture.workspaceFileURL)
        let workspaceID = try #require(fixture.store.state.coordinatorWorkspaceID)
        try await fixture.waitUntil("the open prompt") { fixture.controller.promptIsOpenForTesting }

        // Claude took the first message. The second never reached it.
        let transcript = URL(filePath: conversations.runtimeHome).appendingPathComponent("native-direct.jsonl")
        try Data(#"""
        {"type":"user","uuid":"uuid-taken","message":{"role":"user","content":"Summarize the open pull requests"}}

        """#.utf8).write(to: transcript)
        try CoordinatorWorkspaceRecord(
            workspaceID: workspaceID,
            panelID: fixture.panelID,
            directSession: .init(
                nativeSessionID: "native-direct",
                transcriptPath: transcript.path,
                scopedWorkspaceIDs: nil,
                messagesInTurn: [
                    .init(id: "mac-1", messageID: "uuid-taken", text: "Summarize the open pull requests", byUser: true),
                    .init(id: "mac-2", messageID: "uuid-untaken", text: "Only the ones of this week", byUser: true),
                ]
            )
        ).save(to: recordFile)
        fixture.relaunch()
        conversations.service.installCoordinatorQueue(from: fixture.controller)
        fixture.controller.recoverDirectTurnForTesting(resumes: true)

        conversations.sessionRuntimeStore.markDirectSession(sessionID: conversations.sessionID)
        let session = DirectSessionStandIn(
            panelID: fixture.panelID, sessionID: conversations.sessionID, service: conversations.service
        )
        conversations.service.attachDirectSession(session)
        fixture.chat.show(panelID: fixture.panelID)
        let macNotice = CoordinatorChatModel.Notice.turnCutOff(message: "Summarize the open pull requests", agent: .claude)
        try await fixture.waitUntil("the Mac's notice") { fixture.chat.notice == macNotice }
        let conversationID = try await fixture.waitFor("the live conversation") {
            conversations.conversationID(ofPanel: fixture.panelID)
        }
        let credential = conversations.nativeCredential

        let queue = try #require(try conversations.gatewayCoordinatorQueue(credential: credential).queue)
        #expect(queue.conversationID == conversationID)
        #expect(queue.cutOffTurn == RemoteCoordinatorCutOffTurn(
            id: "uuid-taken", message: "Summarize the open pull requests", agentName: "Claude Code"
        ))
        #expect(queue.endedAgent == nil)
        #expect(queue.entries.map(\.text) == ["Only the ones of this week"])
        #expect(queue.entries.allSatisfy { $0.isHeld && $0.quitBeforeTaken && $0.typingWasInterrupted == false })
        // Under a new ID, with the one its sender knows: a phone that sent
        // it shows this row in place of its own record of the send.
        #expect(queue.entries.map(\.originalID) == ["mac-2"])
        #expect(queue.entries.allSatisfy { $0.id != "mac-2" })
        #expect(CoordinatorQueueSnapshot.load(from: try #require(fixture.queueFileURL))?.paused.map(\.originalID) == ["mac-2"])
        #expect(Self.coordinatorRevision(conversations) == queue.revision)

        // A tap that names another notice: the Mac's notice stays.
        let late = try conversations.gatewayQueueUpdate(RemoteConversationQueueUpdateRequest(
            conversationID: conversationID, action: action, clientRequestID: "an-earlier-notice"
        ), credential: credential)
        #expect(late.result == .stale)
        #expect(fixture.controller.cutOffMessage != nil)
        #expect(session.written.isEmpty)

        if end == .newMessage {
            // The user goes on with another message from the device.
            guard case .openPrompt(let epoch)? = fixture.chat.summary?.inputAvailability else {
                Issue.record("Expected an open prompt, got \(String(describing: fixture.chat.summary?.inputAvailability))")
                return
            }
            let sent = try conversations.gatewaySend(RemoteMessageSendRequest(
                conversationID: conversationID, clientRequestID: "phone-new",
                expectedInputEpoch: epoch, text: "Never mind, list the failing checks"
            ), credential: credential)
            #expect(sent.result == .accepted(epoch: epoch))
        } else {
            let acted = try conversations.gatewayQueueUpdate(RemoteConversationQueueUpdateRequest(
                conversationID: conversationID, action: action, clientRequestID: queue.cutOffTurn?.id
            ), credential: credential)
            #expect(acted.result == .updated)
        }
        #expect(fixture.controller.cutOffMessage == nil)
        try await fixture.waitUntil("the Mac's chat without the notice") { fixture.chat.notice == nil }
        #expect(CoordinatorWorkspaceRecord.load(from: recordFile)?.directSession?.cutOffMessage == nil)
        switch end {
        case .sendAgain:
            // The same text, once, as a new message.
            try await fixture.waitUntil("the message sent again") { session.written.count == 1 }
            #expect(session.written.first?.contains("Summarize the open pull requests") == true)
        case .newMessage:
            #expect(session.written.count == 1)
            #expect(session.written.first?.contains("Never mind, list the failing checks") == true)
        case .dismiss:
            #expect(session.written.isEmpty)
        }

        // The device's next read has no notice, under a new revision, and
        // the untaken message still waits.
        let after = try #require(try conversations.gatewayCoordinatorQueue(credential: credential).queue)
        #expect(after.cutOffTurn == nil)
        #expect(after.revision != queue.revision)
        #expect(Self.coordinatorRevision(conversations) == after.revision)
        #expect(after.entries.contains { $0.quitBeforeTaken })

        // The same tap again, after a lost answer: nothing more happens.
        let again = try conversations.gatewayQueueUpdate(RemoteConversationQueueUpdateRequest(
            conversationID: conversationID, action: action, clientRequestID: queue.cutOffTurn?.id
        ), credential: credential)
        #expect(again.result == .unchanged)
        #expect(session.written.count == (end == .dismiss ? 0 : 1))
    }

    // MARK: - The agent ended by itself

    /// Claude Code ends by itself while Toastty runs. A device reads why
    /// with the queue, and, when Toastty saved the conversation, the
    /// conversation that Resume goes on with: the one that the coordinator
    /// had. Resume from the device starts the agent as Resume in the Mac's
    /// chat does. Without a saved conversation there is nothing to resume.
    @MainActor
    @Test(arguments: [true, false])
    func aDeviceReadsThatTheAgentEndedAndResumesIt(savedConversation: Bool) async throws {
        let fixture = try CoordinatorChatFixture(
            pairsNativeDevice: true, savesWorkspaceRecord: true, agent: .claude,
            initialUserMessages: ["Check the open pull requests"]
        )
        defer { fixture.tearDown() }
        let conversations = fixture.conversations
        conversations.enableGateway()
        if savedConversation {
            try CoordinatorWorkspaceRecord(
                workspaceID: try #require(fixture.store.state.coordinatorWorkspaceID),
                panelID: fixture.panelID,
                directSession: .init(
                    nativeSessionID: "native-direct",
                    transcriptPath: conversations.resumeRecord.sessionFilePath,
                    scopedWorkspaceIDs: nil
                )
            ).save(to: try #require(fixture.workspaceFileURL))
            fixture.relaunch()
        }
        conversations.service.installCoordinatorQueue(from: fixture.controller)
        fixture.chat.show(panelID: fixture.panelID)
        let conversationID = try await fixture.waitFor("the live conversation") {
            conversations.conversationID(ofPanel: fixture.panelID)
        }
        let credential = conversations.nativeCredential
        let running = try #require(try conversations.gatewayCoordinatorQueue(credential: credential).queue)
        #expect(running.endedAgent == nil)
        let session = DirectSessionStandIn(
            panelID: fixture.panelID, sessionID: conversations.sessionID, service: conversations.service
        )
        conversations.service.attachDirectSession(session)
        conversations.sessionRuntimeStore.markDirectSession(sessionID: conversations.sessionID)
        session.agentWrites(Self.start)

        // What the end of the process does.
        #expect(conversations.store.send(.updateTerminalPanelResumeRecord(panelID: fixture.panelID, resumeRecord: nil)))
        fixture.controller.noteDirectSessionEndedForTesting(reason: "Claude Code ended (status 9).")
        conversations.service.detachDirectSession(session)
        conversations.sessionRuntimeStore.stopSession(sessionID: conversations.sessionID, at: Date())
        try await fixture.waitUntil("the agent's end") { fixture.controller.status?.agentState == .notRunning }

        // The service drops the ended conversation from its list after its
        // registry debounce.
        let ended = try await fixture.waitFor("the queue without a live conversation") {
            (try? conversations.gatewayCoordinatorQueue(credential: credential).queue).flatMap {
                $0.conversationID == nil ? $0 : nil
            }
        }
        #expect(ended.cutOffTurn == nil)
        #expect(ended.endedAgent == RemoteCoordinatorEndedAgent(
            reason: "Claude Code ended (status 9).",
            resumableConversationID: savedConversation ? conversationID : nil
        ))
        #expect(ended.revision != running.revision)
        #expect(Self.coordinatorRevision(conversations) == ended.revision)

        // A Resume that names another conversation resumes nothing.
        let other = try conversations.gatewayQueueUpdate(RemoteConversationQueueUpdateRequest(
            conversationID: RemoteConversationID(rawValue: UUID()), action: .coordinatorResumeAgent
        ), credential: credential)
        #expect(other.result == (savedConversation ? .stale : .unchanged))
        #expect(fixture.controller.endedAgentReason != nil)

        // Resume starts an agent on the Mac: a device that may not start
        // sessions is refused, and nothing starts.
        let device = try #require(conversations.service.devices.first { $0.authKind == .native })
        conversations.service.setDeviceSessionStart(false, for: device.id)
        let refused = try conversations.gatewayQueueUpdate(RemoteConversationQueueUpdateRequest(
            conversationID: conversationID, action: .coordinatorResumeAgent
        ), credential: credential)
        #expect(refused.result == .startNotAllowed)
        #expect(fixture.controller.status?.agentState == .notRunning)
        #expect(fixture.controller.endedAgentReason != nil)
        conversations.service.setDeviceSessionStart(true, for: device.id)

        let resume = try conversations.gatewayQueueUpdate(RemoteConversationQueueUpdateRequest(
            conversationID: conversationID, action: .coordinatorResumeAgent
        ), credential: credential)
        #expect(resume.result == (savedConversation ? .updated : .unchanged))
        guard savedConversation else { return }
        // The Mac started the agent. This fixture has no launcher, so the
        // start fails, without an alert on the Mac. The device reads why,
        // with nothing to resume.
        let failure = try await Self.waitForFailedStartAfterResume(fixture)
        let afterStart = try #require(try conversations.gatewayCoordinatorQueue(credential: credential).queue)
        #expect(afterStart.endedAgent == RemoteCoordinatorEndedAgent(reason: failure))
        let again = try conversations.gatewayQueueUpdate(RemoteConversationQueueUpdateRequest(
            conversationID: conversationID, action: .coordinatorResumeAgent
        ), credential: credential)
        #expect(again.result == .unchanged)
    }

    /// Claude Code ended because it lost its Claude plan sign-in. The Mac
    /// offers Sign In and no Resume: a start without the sign-in fails
    /// again. A device reads the reason with no conversation to resume,
    /// and its Resume changes nothing, also with a saved conversation.
    @MainActor
    @Test func aLostSignInIsNotADevicesToResume() async throws {
        let fixture = try CoordinatorChatFixture(
            pairsNativeDevice: true, savesWorkspaceRecord: true, agent: .claude,
            initialUserMessages: ["Check the open pull requests"]
        )
        defer { fixture.tearDown() }
        let conversations = fixture.conversations
        conversations.enableGateway()
        try CoordinatorWorkspaceRecord(
            workspaceID: try #require(fixture.store.state.coordinatorWorkspaceID),
            panelID: fixture.panelID,
            directSession: .init(
                nativeSessionID: "native-direct",
                transcriptPath: conversations.resumeRecord.sessionFilePath,
                scopedWorkspaceIDs: nil
            )
        ).save(to: try #require(fixture.workspaceFileURL))
        fixture.relaunch()
        conversations.service.installCoordinatorQueue(from: fixture.controller)
        fixture.chat.show(panelID: fixture.panelID)
        let conversationID = try await fixture.waitFor("the live conversation") {
            conversations.conversationID(ofPanel: fixture.panelID)
        }
        let session = DirectSessionStandIn(
            panelID: fixture.panelID, sessionID: conversations.sessionID, service: conversations.service
        )
        conversations.service.attachDirectSession(session)
        conversations.sessionRuntimeStore.markDirectSession(sessionID: conversations.sessionID)
        session.agentWrites(Self.start)

        let reason = "Claude Code lost its Claude plan sign-in. Sign in with `claude auth login`, then start the coordinator again."
        #expect(conversations.store.send(.updateTerminalPanelResumeRecord(panelID: fixture.panelID, resumeRecord: nil)))
        fixture.controller.noteDirectSessionEndedForTesting(reason: reason, needsSignIn: true)
        conversations.service.detachDirectSession(session)
        conversations.sessionRuntimeStore.stopSession(sessionID: conversations.sessionID, at: Date())
        try await fixture.waitUntil("the agent's end") { fixture.controller.status?.agentState == .notRunning }
        // The Mac has the conversation, and offers Sign In in place of Resume.
        #expect(fixture.controller.canResumeEndedAgent)
        #expect(fixture.controller.status?.startFailureNeedsSignIn == true)

        let credential = conversations.nativeCredential
        let ended = try await fixture.waitFor("the queue without a live conversation") {
            (try? conversations.gatewayCoordinatorQueue(credential: credential).queue).flatMap {
                $0.conversationID == nil ? $0 : nil
            }
        }
        #expect(ended.endedAgent == RemoteCoordinatorEndedAgent(reason: reason, resumableConversationID: nil))
        let resume = try conversations.gatewayQueueUpdate(RemoteConversationQueueUpdateRequest(
            conversationID: conversationID, action: .coordinatorResumeAgent
        ), credential: credential)
        #expect(resume.result == .unchanged)
        #expect(fixture.controller.status?.agentState == .notRunning)
        #expect(fixture.controller.endedAgentReason == reason)
    }

    /// The agent of a coordinator in a terminal ends by itself. As for a
    /// direct session, a device reads why with the queue, and the
    /// conversation that Resume goes on with: the one the device knows.
    /// Resume from the device starts the agent as Resume in the Mac's chat
    /// does; `CoordinatorControllerTests` checks that this start resumes
    /// the conversation in the same terminal.
    @MainActor
    @Test func aDeviceReadsThatATerminalCoordinatorsAgentEndedAndResumesIt() async throws {
        let fixture = try CoordinatorChatFixture(
            pairsNativeDevice: true, savesWorkspaceRecord: true, agent: .claude,
            initialUserMessages: ["Check the open pull requests"]
        )
        defer { fixture.tearDown() }
        let conversations = fixture.conversations
        conversations.enableGateway()
        conversations.service.installCoordinatorQueue(from: fixture.controller)
        fixture.chat.show(panelID: fixture.panelID)
        let conversationID = try await fixture.waitFor("the live conversation") {
            conversations.conversationID(ofPanel: fixture.panelID)
        }
        try conversations.appendToTranscript(Data((#"{"type":"user","uuid":"u-1","timestamp":"2026-08-07T10:00:30.000Z","message":{"role":"user","content":"Summarize the open pull requests"}}"# + "\n").utf8))
        try await fixture.waitUntil("the message's row") { fixture.chat.presentation.rows.contains { row in
            if case .sessionBindingChanged = row.content { return false }
            return true
        } }
        let credential = conversations.nativeCredential
        let running = try #require(try conversations.gatewayCoordinatorQueue(credential: credential).queue)
        #expect(running.endedAgent == nil)

        // What the end of the agent in the terminal does.
        #expect(conversations.store.send(.updateTerminalPanelResumeRecord(panelID: fixture.panelID, resumeRecord: nil)))
        conversations.sessionRuntimeStore.stopSession(sessionID: conversations.sessionID, at: Date())
        try await fixture.waitUntil("the agent's end") { fixture.controller.status?.agentState == .notRunning }
        #expect(fixture.controller.canResumeEndedAgent)

        let ended = try await fixture.waitFor("the queue without a live conversation") {
            (try? conversations.gatewayCoordinatorQueue(credential: credential).queue).flatMap {
                $0.conversationID == nil ? $0 : nil
            }
        }
        #expect(ended.endedAgent == RemoteCoordinatorEndedAgent(
            reason: "Claude Code ended.", resumableConversationID: conversationID
        ))
        #expect(ended.revision != running.revision)
        #expect(Self.coordinatorRevision(conversations) == ended.revision)

        // A Resume that names another conversation resumes nothing.
        let other = try conversations.gatewayQueueUpdate(RemoteConversationQueueUpdateRequest(
            conversationID: RemoteConversationID(rawValue: UUID()), action: .coordinatorResumeAgent
        ), credential: credential)
        #expect(other.result == .stale)
        #expect(fixture.controller.endedAgentName == "Claude Code")

        // A device that may not start sessions is refused.
        let device = try #require(conversations.service.devices.first { $0.authKind == .native })
        conversations.service.setDeviceSessionStart(false, for: device.id)
        let refused = try conversations.gatewayQueueUpdate(RemoteConversationQueueUpdateRequest(
            conversationID: conversationID, action: .coordinatorResumeAgent
        ), credential: credential)
        #expect(refused.result == .startNotAllowed)
        #expect(fixture.controller.endedAgentName == "Claude Code")
        conversations.service.setDeviceSessionStart(true, for: device.id)

        let resume = try conversations.gatewayQueueUpdate(RemoteConversationQueueUpdateRequest(
            conversationID: conversationID, action: .coordinatorResumeAgent
        ), credential: credential)
        #expect(resume.result == .updated)
        // This fixture has no launcher, so the start fails, without an
        // alert on the Mac. The device reads why, with nothing to resume.
        let failure = try await Self.waitForFailedStartAfterResume(fixture)
        let afterStart = try #require(try conversations.gatewayCoordinatorQueue(credential: credential).queue)
        #expect(afterStart.endedAgent == RemoteCoordinatorEndedAgent(reason: failure))
    }

    /// Waits for the end of the start that a device's Resume made, which
    /// fails in these fixtures, and returns its reason.
    @MainActor
    private static func waitForFailedStartAfterResume(_ fixture: CoordinatorChatFixture) async throws -> String {
        try await fixture.waitFor("the start that Resume made") {
            fixture.controller.endedAgentName == nil ? fixture.controller.endedAgentReason : nil
        }
    }

    // MARK: - A device's own waiting message

    /// A message that a device queued for the coordinator waits in the
    /// conversation's send queue, which is in memory. Toastty saves its
    /// copy while it waits, for a direct session and for a coordinator in a
    /// terminal, and removes the copy when the message leaves that queue.
    /// A message with files keeps the uploads apart from its text, with the
    /// names that the user gave the files.
    @MainActor
    @Test(arguments: [true, false])
    func aDevicesWaitingMessageIsSavedWhileItWaits(direct: Bool) async throws {
        let fixture = try CoordinatorChatFixture(
            pairsNativeDevice: true, savesQueue: true, savesWorkspaceRecord: true, agent: direct ? .claude : .codex
        )
        defer { fixture.tearDown() }
        let conversations = fixture.conversations
        conversations.enableGateway()
        conversations.service.installCoordinatorQueue(from: fixture.controller)
        let queueFile = try #require(fixture.queueFileURL)
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the open prompt") { fixture.controller.promptIsOpenForTesting }
        if direct {
            conversations.sessionRuntimeStore.markDirectSession(sessionID: conversations.sessionID)
            let session = DirectSessionStandIn(
                panelID: fixture.panelID, sessionID: conversations.sessionID, service: conversations.service
            )
            conversations.service.attachDirectSession(session)
            try fixture.controller.send("Check the build", byUser: true, id: "mac-1")
            try await fixture.waitUntil("the message given to the process") { session.written.count == 1 }
            let messageID = try session.lastMessageID()
            session.agentWrites(Self.start)
            session.agentWrites(#"{"type":"user","uuid":"\#(messageID)","isReplay":true,"message":{"role":"user","content":"Check the build"}}"#)
        } else {
            try fixture.startTurn(1, userText: "Check the build")
        }
        let turnEpoch = try await fixture.waitFor("the running turn") { fixture.chat.summary?.inputControl?.turnEpoch }
        let conversationID = try #require(fixture.chat.summary?.conversationID)
        let credential = conversations.nativeCredential

        let queued = try conversations.gatewaySend(RemoteMessageSendRequest(
            conversationID: conversationID, clientRequestID: "phone-1",
            expectedInputEpoch: turnEpoch, text: "From the phone", deliveryMode: .queue
        ), credential: credential)
        #expect(queued.result == .queued(position: 1))
        let withFile = try await conversations.gatewaySendWithAttachments(RemoteMessageSendRequest(
            conversationID: conversationID, clientRequestID: "phone-2",
            expectedInputEpoch: turnEpoch, text: "Here is the screenshot",
            attachments: [RemoteMessageAttachment(filename: "photo.png", data: Self.png)], deliveryMode: .queue
        ), credential: credential)
        #expect(withFile == .queued(position: 2))
        let saved = try #require(CoordinatorQueueSnapshot.load(from: queueFile)?.deviceQueued)
        #expect(saved.map(\.id) == ["phone-1", "phone-2"])
        #expect(saved.map(\.text) == ["From the phone", "Here is the screenshot"])
        #expect(saved[0].files == nil)
        let file = try #require(saved[1].files?.first)
        #expect(file.name == "photo.png")
        #expect(URL(filePath: file.path).deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
            == conversations.service.attachmentStoreDirectoryURL.standardizedFileURL)

        // The device removes them: their copies go too.
        for id in ["phone-1", "phone-2"] {
            let removed = try conversations.gatewayQueueUpdate(RemoteConversationQueueUpdateRequest(
                conversationID: conversationID, action: .remove, clientRequestID: id
            ), credential: credential)
            #expect(removed.result == .updated)
        }
        #expect(CoordinatorQueueSnapshot.load(from: queueFile)?.deviceQueued == nil)
    }

    /// How the coordinator's conversation ends while a device's messages
    /// wait in its send queue.
    enum ConversationEnd: CaseIterable {
        /// Claude Code in a direct session ends by itself.
        case directSessionEnds
        /// The agent in the coordinator's terminal ends by itself.
        case terminalAgentEnds
        /// The terminal's agent goes on in another conversation: a new
        /// binding while the panel keeps an agent.
        case newBinding
    }

    /// The coordinator's conversation ends while a device's messages wait
    /// in its send queue. Each one waits with the coordinator's paused
    /// entries, under the device's ID and marked as not sent, as after a
    /// quit: on the Mac, in the device's read, and in the saved queue.
    /// Nothing is sent. The files of a message are copied into the
    /// coordinator's folder under the names the user gave them, the
    /// uploads go, and Remove deletes the copies. A relaunch keeps each
    /// message once.
    @MainActor
    @Test(arguments: ConversationEnd.allCases)
    func aDevicesWaitingMessageIsHeldWhenTheConversationEnds(end: ConversationEnd) async throws {
        let direct = end == .directSessionEnds
        let fixture = try CoordinatorChatFixture(
            pairsNativeDevice: true, savesQueue: true, savesWorkspaceRecord: true, agent: direct ? .claude : .codex
        )
        defer { fixture.tearDown() }
        let conversations = fixture.conversations
        conversations.enableGateway()
        conversations.service.installCoordinatorQueue(from: fixture.controller)
        let queueFile = try #require(fixture.queueFileURL)
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the open prompt") { fixture.controller.promptIsOpenForTesting }
        var session: DirectSessionStandIn?
        if direct {
            conversations.sessionRuntimeStore.markDirectSession(sessionID: conversations.sessionID)
            let standIn = DirectSessionStandIn(
                panelID: fixture.panelID, sessionID: conversations.sessionID, service: conversations.service
            )
            conversations.service.attachDirectSession(standIn)
            session = standIn
            try fixture.controller.send("Check the build", byUser: true, id: "mac-1")
            try await fixture.waitUntil("the message given to the process") { standIn.written.count == 1 }
            let messageID = try standIn.lastMessageID()
            standIn.agentWrites(Self.start)
            standIn.agentWrites(#"{"type":"user","uuid":"\#(messageID)","isReplay":true,"message":{"role":"user","content":"Check the build"}}"#)
        } else {
            try fixture.startTurn(1, userText: "Check the build")
        }
        let turnEpoch = try await fixture.waitFor("the running turn") { fixture.chat.summary?.inputControl?.turnEpoch }
        let conversationID = try #require(fixture.chat.summary?.conversationID)
        let credential = conversations.nativeCredential
        let queued = try conversations.gatewaySend(RemoteMessageSendRequest(
            conversationID: conversationID, clientRequestID: "phone-1",
            expectedInputEpoch: turnEpoch, text: "Also check the staging deploy", deliveryMode: .queue
        ), credential: credential)
        #expect(queued.result == .queued(position: 1))
        let withFile = try await conversations.gatewaySendWithAttachments(RemoteMessageSendRequest(
            conversationID: conversationID, clientRequestID: "phone-2",
            expectedInputEpoch: turnEpoch, text: "Here is the screenshot",
            attachments: [RemoteMessageAttachment(filename: "photo.png", data: Self.png)], deliveryMode: .queue
        ), credential: credential)
        #expect(withFile == .queued(position: 2))
        #expect(Self.uploads(conversations).count == 1)

        switch end {
        case .directSessionEnds:
            #expect(conversations.store.send(.updateTerminalPanelResumeRecord(panelID: fixture.panelID, resumeRecord: nil)))
            fixture.controller.noteDirectSessionEndedForTesting(reason: "Claude Code ended (status 9).")
            if let session { conversations.service.detachDirectSession(session) }
            conversations.sessionRuntimeStore.stopSession(sessionID: conversations.sessionID, at: Date())
        case .terminalAgentEnds:
            #expect(conversations.store.send(.updateTerminalPanelResumeRecord(panelID: fixture.panelID, resumeRecord: nil)))
            conversations.sessionRuntimeStore.stopSession(sessionID: conversations.sessionID, at: Date())
        case .newBinding:
            var rebound = conversations.resumeRecord
            rebound.sessionFilePath += ".resumed"
            try Data().write(to: URL(filePath: rebound.sessionFilePath))
            #expect(conversations.store.send(.updateTerminalPanelResumeRecord(panelID: fixture.panelID, resumeRecord: rebound)))
        }
        try await fixture.waitUntil("the held messages") {
            fixture.controller.pausedEntries.map(\.id) == ["phone-1", "phone-2"]
        }
        #expect(fixture.controller.pausedEntries.allSatisfy { $0.quitBeforeTaken && $0.typingWasInterrupted == false })
        #expect(fixture.controller.pausedEntries.map(\.originalID) == [nil, nil])
        #expect(fixture.controller.pausedEntries[0].text == "Also check the staging deploy")
        // The Mac's chat says so, and names the agent of the conversation,
        // also after that agent ended.
        let agentName = direct ? "Claude Code" : "Codex"
        try await fixture.waitUntil("the Mac chat's warnings") {
            let warnings = fixture.chat.presentation.sendItems.compactMap { item -> String? in
                guard case .queued(let queued) = item.content else { return nil }
                return queued.warning
            }
            return warnings == Array(repeating: CoordinatorChatModel.quitBeforeTakenWarning(agentName: agentName), count: 2)
        }

        // The file is the coordinator's now, under the user's name, and
        // the upload goes.
        let held = fixture.controller.pausedEntries[1]
        let (heldText, paths) = try #require(CoordinatorMessageHeader.attachedFiles(in: held.text))
        #expect(heldText == "Here is the screenshot")
        let copy = URL(filePath: try #require(paths.first))
        #expect(paths.count == 1)
        #expect(copy.lastPathComponent == "photo.png")
        #expect(fixture.controller.attachments.isStagedCopy(copy))
        #expect(try Data(contentsOf: copy) == Self.png)
        try await fixture.waitUntil("the upload's removal") { Self.uploads(conversations).isEmpty }

        // Saved as held entries, and not as the conversation's.
        let saved = try #require(CoordinatorQueueSnapshot.load(from: queueFile))
        #expect(saved.paused.map(\.id) == ["phone-1", "phone-2"])
        #expect(saved.paused.map(\.quitBeforeTaken) == [true, true])
        #expect(saved.deviceQueued == nil)

        // A device reads them as held messages that were not sent, under
        // its own IDs, so it shows each one once.
        let queue = try #require(try conversations.gatewayCoordinatorQueue(credential: credential).queue)
        #expect(queue.heldEntries.map(\.id) == ["phone-1", "phone-2"])
        #expect(queue.heldEntries.allSatisfy { $0.quitBeforeTaken })
        #expect(queue.heldEntries.map(\.fileNames) == [[], ["photo.png"]])
        #expect(queue.heldSetToken != nil)

        // Nothing went to the agent.
        if let session {
            #expect(session.written.count == 1)
        } else {
            #expect(fixture.delivered.texts.contains { $0.contains("staging deploy") || $0.contains("screenshot") } == false)
        }

        // Remove on the Mac deletes the copy.
        _ = try fixture.controller.removeQueuedEntry(id: "phone-2", discardingAttachments: true)
        #expect(FileManager.default.fileExists(atPath: copy.path) == false)
        fixture.relaunch()
        #expect(fixture.controller.pausedEntries.map(\.id) == ["phone-1"])
        #expect(fixture.controller.pausedEntries.allSatisfy { $0.quitBeforeTaken })
    }

    /// A device chooses the ID of its message, and can choose the name of a
    /// folder that holds the files of one of the Mac's messages. Remove on
    /// its held row deletes the files that came with the device's message,
    /// and the Mac's messages keep theirs.
    @MainActor
    @Test func removeOnADevicesHeldMessageDeletesOnlyItsOwnFiles() async throws {
        let fixture = try CoordinatorChatFixture(pairsNativeDevice: true, savesQueue: true, savesWorkspaceRecord: true)
        defer { fixture.tearDown() }
        let conversations = fixture.conversations
        conversations.enableGateway()
        conversations.service.installCoordinatorQueue(from: fixture.controller)
        let attachments = fixture.controller.attachments
        let notes = URL(filePath: conversations.runtimeHome).appending(path: "notes.txt", directoryHint: .notDirectory)
        try Data("notes".utf8).write(to: notes)
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the open prompt") { fixture.controller.promptIsOpenForTesting }

        // The files of a message from an earlier run, and of one that was
        // typed in this run. The conversation refuses the ID of the second
        // as a duplicate, but not the same ID in small letters, which names
        // the same folder on a Mac's disk.
        let earlier = UUID()
        let earlierCopy = try #require(try attachments.stage([notes], messageID: earlier).first)
        let typed = CoordinatorUserMessage(text: "Read the notes", files: [notes], quickEntry: .init())
        #expect(try await fixture.controller.sendUserMessage(typed).wasTyped)
        let typedCopy = attachments.directoryURL.appending(path: "\(typed.id.uuidString)/notes.txt", directoryHint: .notDirectory)
        #expect(attachments.isStagedCopy(typedCopy))

        try fixture.startTurn(1, userText: "Read the notes")
        let turnEpoch = try await fixture.waitFor("the running turn") { fixture.chat.summary?.inputControl?.turnEpoch }
        let conversationID = try #require(fixture.chat.summary?.conversationID)
        let credential = conversations.nativeCredential
        let ids = [earlier.uuidString, typed.id.uuidString.lowercased()]
        for (index, id) in ids.enumerated() {
            let queued = try await conversations.gatewaySendWithAttachments(RemoteMessageSendRequest(
                conversationID: conversationID, clientRequestID: id,
                expectedInputEpoch: turnEpoch, text: "From the phone",
                attachments: [RemoteMessageAttachment(filename: "photo.png", data: Self.png)], deliveryMode: .queue
            ), credential: credential)
            #expect(queued == .queued(position: index + 1))
        }

        // The terminal's agent goes on in another conversation.
        var rebound = conversations.resumeRecord
        rebound.sessionFilePath += ".resumed"
        try Data().write(to: URL(filePath: rebound.sessionFilePath))
        #expect(conversations.store.send(.updateTerminalPanelResumeRecord(panelID: fixture.panelID, resumeRecord: rebound)))
        try await fixture.waitUntil("the held messages") { fixture.controller.pausedEntries.map(\.id) == ids }

        // The phone removes each of its rows.
        for (index, id) in ids.enumerated() {
            let held = try #require(fixture.controller.pausedEntries.first)
            let photo = URL(filePath: try #require(CoordinatorMessageHeader.attachedFiles(in: held.text)?.paths.first))
            #expect(attachments.isStagedCopy(photo))
            let removed = try conversations.gatewayQueueUpdate(RemoteConversationQueueUpdateRequest(
                conversationID: conversationID, action: .coordinatorRemove, clientRequestID: id
            ), credential: credential)
            #expect(removed.result == .updated)
            #expect(fixture.controller.pausedEntries.map(\.id) == Array(ids.dropFirst(index + 1)))
            #expect(FileManager.default.fileExists(atPath: photo.deletingLastPathComponent().path) == false)
        }
        #expect(attachments.isStagedCopy(earlierCopy))
        #expect(attachments.isStagedCopy(typedCopy))
    }

    /// A device chooses the ID of its message, and can choose the one of a
    /// message that waits on the Mac. The gateway refuses it, so the device
    /// knows that it was not sent, and the Mac's message is typed. Sent
    /// again under an ID of its own, the device's message is typed too.
    @MainActor
    @Test(arguments: [RemoteMessageDeliveryMode.queue, .steer])
    func aDevicesMessageCannotTakeTheIDOfAWaitingMessage(mode: RemoteMessageDeliveryMode) async throws {
        let fixture = try CoordinatorChatFixture(pairsNativeDevice: true)
        defer { fixture.tearDown() }
        let conversations = fixture.conversations
        conversations.enableGateway()
        conversations.service.installCoordinatorQueue(from: fixture.controller)
        fixture.chat.show(panelID: fixture.panelID)
        try fixture.startTurn(1, userText: "Check the build")
        let turnEpoch = try await fixture.waitFor("the running turn") { fixture.chat.summary?.inputControl?.turnEpoch }
        let conversationID = try #require(fixture.chat.summary?.conversationID)
        #expect(try fixture.controller.send("From the Mac", byUser: true, id: "shared").isQueued)

        var fromPhone = RemoteMessageSendRequest(
            conversationID: conversationID, clientRequestID: "shared",
            expectedInputEpoch: turnEpoch, text: "From the phone", deliveryMode: mode
        )
        let refused = try conversations.gatewaySend(fromPhone, credential: conversations.nativeCredential)
        #expect(refused.result == .rejected(reason: .epochMismatch))
        #expect(fixture.delivered.texts.isEmpty)
        fromPhone.clientRequestID = "phone-1"
        fromPhone.deliveryMode = .queue
        let queued = try conversations.gatewaySend(fromPhone, credential: conversations.nativeCredential)
        #expect(queued.result == .queued(position: 1))

        try fixture.endTurn(1)
        try await fixture.waitUntil("the phone's message") { fixture.delivered.texts.count == 1 }
        try fixture.runTurn(2, userText: "From the phone")
        try await fixture.waitUntil("the Mac's message") { fixture.controller.queuedEntries.isEmpty }
        #expect(fixture.delivered.texts == ["From the phone", "From the Mac"])
    }

    /// Toastty quit while a device's message waited. After the relaunch it
    /// waits with the paused entries, under its own ID and marked as not
    /// sent, and a device reads it so. Nothing is sent without the user,
    /// and a second relaunch makes no second copy. When the process got the
    /// message just before the quit, the turn's recovery decides instead:
    /// a taken message does not wait at all, and one that Claude never
    /// took, such as a steer during a tool call, waits under a new ID that
    /// names the phone's own ID.
    @MainActor
    @Test func aDevicesWaitingMessageComesBackHeldAfterAQuit() async throws {
        let fixture = try CoordinatorChatFixture(
            pairsNativeDevice: true, savesQueue: true, savesWorkspaceRecord: true, agent: .claude
        )
        defer { fixture.tearDown() }
        let conversations = fixture.conversations
        conversations.enableGateway()
        let queueFile = try #require(fixture.queueFileURL)
        let recordFile = try #require(fixture.workspaceFileURL)
        let workspaceID = try #require(fixture.store.state.coordinatorWorkspaceID)
        try await fixture.waitUntil("the open prompt") { fixture.controller.promptIsOpenForTesting }

        // The file as the quit left it: three messages of a phone waited.
        // The process had got the first one, and Claude took it, just
        // before the quit. The last one has a file, which Toastty stored
        // as an upload.
        let uploadFolder = conversations.service.attachmentStoreDirectoryURL.appending(
            path: UUID().uuidString, directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: uploadFolder, withIntermediateDirectories: true)
        let upload = uploadFolder.appending(path: "\(UUID().uuidString).png", directoryHint: .notDirectory)
        try Self.png.write(to: upload)
        try CoordinatorQueueSnapshot(
            workspaceID: workspaceID,
            queued: [],
            paused: [],
            deviceQueued: [
                .init(id: "phone-taken", text: "Taken before the quit"),
                .init(id: "phone-1", text: "From the phone"),
                .init(id: "phone-file", text: "Here is the screenshot", files: [.init(path: upload.path, name: "photo.png")]),
            ]
        ).save(to: queueFile)
        let transcript = URL(filePath: conversations.runtimeHome).appendingPathComponent("native-direct.jsonl")
        try Data(#"""
        {"type":"user","uuid":"uuid-phone-taken","message":{"role":"user","content":"Taken before the quit"}}

        """#.utf8).write(to: transcript)
        try CoordinatorWorkspaceRecord(
            workspaceID: workspaceID,
            panelID: fixture.panelID,
            directSession: .init(
                nativeSessionID: "native-direct",
                transcriptPath: transcript.path,
                scopedWorkspaceIDs: nil,
                messagesInTurn: [
                    .init(id: "phone-taken", messageID: "uuid-phone-taken", text: "Taken before the quit", byUser: true),
                    .init(id: "phone-steer", messageID: "uuid-phone-steer", text: "Only this week", byUser: true),
                ]
            )
        ).save(to: recordFile)

        fixture.relaunch()
        #expect(fixture.controller.pausedEntries.map(\.id) == ["phone-taken", "phone-1", "phone-file"])
        #expect(fixture.controller.pausedEntries.allSatisfy { $0.quitBeforeTaken })
        // The file is copied into the coordinator's folder, under the
        // user's name, so it stays while the message waits.
        let restored = try #require(CoordinatorMessageHeader.attachedFiles(in: fixture.controller.pausedEntries[2].text))
        #expect(restored.text == "Here is the screenshot")
        let copy = URL(filePath: try #require(restored.paths.first))
        #expect(copy.lastPathComponent == "photo.png")
        #expect(fixture.controller.attachments.isStagedCopy(copy))
        #expect(try Data(contentsOf: copy) == Self.png)
        _ = try fixture.controller.removeQueuedEntry(id: "phone-file", discardingAttachments: true)
        #expect(FileManager.default.fileExists(atPath: copy.path) == false)
        fixture.controller.recoverDirectTurnForTesting(resumes: true)
        // Claude took one of them: its turn was cut off, and it does not
        // wait as a message that was not sent. The steer never reached
        // Claude: it waits in front, under a new ID.
        #expect(fixture.controller.cutOffMessage?.id == "phone-taken")
        #expect(fixture.controller.pausedEntries.map(\.id) == ["recovered-uuid-phone-steer", "phone-1"])
        #expect(fixture.controller.pausedEntries.map(\.originalID) == ["phone-steer", nil])
        let saved = try #require(CoordinatorQueueSnapshot.load(from: queueFile))
        #expect(saved.paused.map(\.id) == ["recovered-uuid-phone-steer", "phone-1"])
        #expect(saved.paused.map(\.quitBeforeTaken) == [true, true])
        #expect(saved.deviceQueued == nil)

        conversations.service.installCoordinatorQueue(from: fixture.controller)
        fixture.chat.show(panelID: fixture.panelID)
        _ = try await fixture.waitFor("the live conversation") { conversations.conversationID(ofPanel: fixture.panelID) }
        let queue = try #require(try conversations.gatewayCoordinatorQueue(credential: conversations.nativeCredential).queue)
        #expect(queue.heldEntries.map(\.id) == ["recovered-uuid-phone-steer", "phone-1"])
        #expect(queue.heldEntries.map(\.originalID) == ["phone-steer", nil])
        #expect(queue.heldEntries.map(\.text) == ["Only this week", "From the phone"])
        #expect(queue.heldEntries.allSatisfy { $0.quitBeforeTaken })
        #expect(queue.heldSetToken != nil)

        // A second quit before the user acts: the same entries, each once.
        fixture.relaunch()
        #expect(fixture.controller.pausedEntries.map(\.id) == ["recovered-uuid-phone-steer", "phone-1"])
        #expect(fixture.controller.pausedEntries.map(\.originalID) == ["phone-steer", nil])
        #expect(fixture.controller.pausedEntries.allSatisfy { $0.quitBeforeTaken })

        // "Steer now" gave the recovered steer to the process again under
        // its new ID, and a third quit came before Claude took it. The
        // phone still knows it by its own ID.
        var again = try #require(CoordinatorWorkspaceRecord.load(from: recordFile))
        again.directSession?.messagesInTurn = [.init(
            id: "recovered-uuid-phone-steer", messageID: "uuid-steer-2", text: "Only this week", byUser: true,
            attachmentFolders: [], originalID: "phone-steer"
        )]
        try again.save(to: recordFile)
        var typing = try #require(CoordinatorQueueSnapshot.load(from: queueFile))
        typing.typingEntryID = "recovered-uuid-phone-steer"
        try typing.save(to: queueFile)
        fixture.relaunch()
        fixture.controller.recoverDirectTurnForTesting(resumes: true)
        #expect(fixture.controller.pausedEntries.map(\.id) == ["recovered-uuid-steer-2", "phone-1"])
        #expect(fixture.controller.pausedEntries.map(\.originalID) == ["phone-steer", nil])
    }

    // MARK: - Older devices and Macs

    /// A phone from before this state reads a queue that carries it, and
    /// ignores what it does not know. A Mac from before sends a queue
    /// without it, and a queue that has no such state is the same bytes as
    /// before. An older Mac cannot decode the new actions: it refuses the
    /// request, and the phone offers them only for state that such a Mac
    /// never sends.
    @Test func olderDevicesAndMacsReadTheQueueSafely() throws {
        let decoder = ConversationEventCoding.makeDecoder()
        let encoder = ConversationEventCoding.makeEncoder()
        let fromAnOlderMac = Data(#"{"protocolVersion":"\#(RemoteGatewayProtocol.version)","revision":"r","entries":[{"id":"a","text":"Held","isHeld":true}]}"#.utf8)
        let old = try decoder.decode(RemoteCoordinatorQueue.self, from: fromAnOlderMac)
        #expect(old.cutOffTurn == nil)
        #expect(old.endedAgent == nil)
        #expect(old.entries.map(\.quitBeforeTaken) == [false])
        let plain = String(decoding: try encoder.encode(old), as: UTF8.self)
        for key in ["cutOffTurn", "endedAgent", "quitBeforeTaken", "originalID"] {
            #expect(plain.contains(key) == false, "\(key)")
        }

        var marked = old
        marked.entries[0].quitBeforeTaken = true
        marked.entries[0].originalID = "phone-1"
        marked.cutOffTurn = RemoteCoordinatorCutOffTurn(id: "uuid-1", message: "Summarize", agentName: "Codex")
        marked.endedAgent = RemoteCoordinatorEndedAgent(
            reason: "Claude Code ended (status 9).", resumableConversationID: RemoteConversationID(rawValue: UUID())
        )
        let body = try encoder.encode(marked)
        #expect(try decoder.decode(RemoteCoordinatorQueue.self, from: body) == marked)
        struct OlderQueue: Decodable {
            struct Entry: Decodable { var id: String; var isHeld: Bool? }
            var revision: String
            var entries: [Entry]
        }
        #expect(try decoder.decode(OlderQueue.self, from: body).entries.map(\.id) == ["a"])
        // A turn from a Mac that names no agent: the phone names Claude Code.
        let unnamed = try encoder.encode(RemoteCoordinatorCutOffTurn(id: "uuid-1", message: "Summarize"))
        #expect(String(decoding: unnamed, as: UTF8.self).contains("agentName") == false)
        // An agent that only a restart helps names no conversation.
        let restartOnly = try encoder.encode(RemoteCoordinatorEndedAgent(reason: "Claude Code ended (status 9)."))
        #expect(String(decoding: restartOnly, as: UTF8.self).contains("resumableConversationID") == false)

        struct OlderRequest: Decodable {
            enum Action: String, Decodable { case remove, resume, coordinatorRemove = "coordinator_remove", coordinatorResume = "coordinator_resume" }
            var action: Action
        }
        for action in [RemoteConversationQueueAction.coordinatorSendCutOffAgain, .coordinatorDismissCutOff, .coordinatorResumeAgent] {
            let request = try encoder.encode(RemoteConversationQueueUpdateRequest(
                conversationID: RemoteConversationID(rawValue: UUID()), action: action, clientRequestID: "uuid-1"
            ))
            #expect(throws: DecodingError.self) { try decoder.decode(OlderRequest.self, from: request) }
        }
    }

    /// The bytes of a PNG file, as a phone uploads one.
    private static let png = Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13])

    /// The folders of the uploads that Toastty stores for paired devices.
    @MainActor
    private static func uploads(_ conversations: LocalConversationFixture) -> [URL] {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: conversations.service.attachmentStoreDirectoryURL, includingPropertiesForKeys: nil
        )) ?? []
        return folders.filter { UUID(uuidString: $0.lastPathComponent) != nil }
    }

    /// The revision that the coordinator's workspace carries in the session
    /// list.
    @MainActor
    private static func coordinatorRevision(_ conversations: LocalConversationFixture) -> String? {
        conversations.service.facadeSessionList(at: .now).workspaces.first(where: \.isCoordinator)?.coordinatorQueueRevision
    }
}

extension LocalConversationFixture {
    /// Sends a message with files through the gateway's own request
    /// handler, as a phone's send with attachments does.
    func gatewaySendWithAttachments(
        _ request: RemoteMessageSendRequest,
        credential: String?
    ) async throws -> RemoteMessageSendResult? {
        var headers = ["tailscale-user-login": "owner@example.com"]
        if let credential { headers["authorization"] = "Bearer \(credential)" }
        let http = RemoteGatewayHTTPRequest(
            method: "POST",
            path: RemoteAttachmentPolicy.sendPath,
            headers: headers,
            body: try JSONEncoder().encode(request)
        )
        guard case .deferredAttachments(let deviceID, let body) = gatewayHandler.handle(http, at: .now) else {
            throw LocalConversationFixtureError.unexpectedGatewayOutcome
        }
        let response = await gatewayHandler.resolveAttachments(deviceID: deviceID, body: body)
        return try? JSONDecoder().decode(RemoteMessageSendResult.self, from: response.body)
    }
}
