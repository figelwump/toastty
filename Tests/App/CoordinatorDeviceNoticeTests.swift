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

    /// A message that a device queued for a direct session waits in the
    /// conversation's send queue, which is in memory. Toastty saves its
    /// copy while it waits, and removes the copy when the message leaves
    /// that queue. A coordinator in a terminal saves none, as before.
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
        let saved = CoordinatorQueueSnapshot.load(from: queueFile)?.deviceQueued
        #expect(saved?.map(\.id) == (direct ? ["phone-1"] : nil))
        #expect(saved?.map(\.text) == (direct ? ["From the phone"] : nil))

        // The device removes it: its copy goes too.
        let removed = try conversations.gatewayQueueUpdate(RemoteConversationQueueUpdateRequest(
            conversationID: conversationID, action: .remove, clientRequestID: "phone-1"
        ), credential: credential)
        #expect(removed.result == .updated)
        #expect(CoordinatorQueueSnapshot.load(from: queueFile)?.deviceQueued == nil)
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

        // The file as the quit left it: two messages of a phone waited. The
        // process had got the first one, and Claude took it, just before
        // the quit.
        try CoordinatorQueueSnapshot(
            workspaceID: workspaceID,
            queued: [],
            paused: [],
            deviceQueued: [
                .init(id: "phone-taken", text: "Taken before the quit"),
                .init(id: "phone-1", text: "From the phone"),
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
        #expect(fixture.controller.pausedEntries.map(\.id) == ["phone-taken", "phone-1"])
        #expect(fixture.controller.pausedEntries.allSatisfy { $0.quitBeforeTaken })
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

        // The recovered steer went to the process again under its new ID,
        // and a third quit came before Claude took it. The phone still
        // knows it by its own ID.
        var again = try #require(CoordinatorWorkspaceRecord.load(from: recordFile))
        again.directSession?.messagesInTurn = [.init(
            id: "recovered-uuid-phone-steer", messageID: "uuid-steer-2", text: "Only this week", byUser: true,
            originalID: "phone-steer"
        )]
        try again.save(to: recordFile)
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

    /// The revision that the coordinator's workspace carries in the session
    /// list.
    @MainActor
    private static func coordinatorRevision(_ conversations: LocalConversationFixture) -> String? {
        conversations.service.facadeSessionList(at: .now).workspaces.first(where: \.isCoordinator)?.coordinatorQueueRevision
    }
}
