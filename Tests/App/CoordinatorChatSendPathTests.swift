@testable import ToasttyApp
import AppKit
import ConversationUI
import CoreState
import Foundation
import RemoteProtocol
import SwiftUI
import Testing

/// The one way into the coordinator, with the real controller, store,
/// session store, terminal registry and `RemoteAccessService`. The agent is
/// one whose conversation Toastty reads, so every message is typed through
/// that conversation's send path, as a phone's message is.
@Suite(.serialized)
struct CoordinatorChatSendPathTests {
    static let digest = """
    \(CoordinatorWakeState.digestHeader)
    - [Fix the unread dot](toastty://task/8C2F1D3A-4B5C-4D6E-8F70-1A2B3C4D5E6F): needsYou (review) at 2026-11-09T18:02:11Z
    \(CoordinatorWakeState.digestFooter)
    """

    @MainActor
    @Test func restartReadsTheNewestPageBeforeShowingHistory() async throws {
        // Saved history exists before the controller starts its reader.
        let fixture = try CoordinatorChatFixture(
            initialUserMessages: (0 ..< 1_000).map { "History message \($0)" }
        )
        defer { fixture.tearDown() }
        var firstShownMessages: [ToasttyTranscriptRow]?
        let observer = fixture.chat.$presentation.sink { presentation in
            guard firstShownMessages == nil,
                  presentation.rows.contains(where: { row in
                      if case .userMessage = row.content { return true }
                      return false
                  }) else { return }
            firstShownMessages = presentation.rows
        }
        defer { observer.cancel() }
        fixture.chat.show(panelID: fixture.panelID)
        // Replay can take much longer than a short pause between batches.
        // Advance the chat's clock while its reader still has work to do.
        fixture.clock.secondsAhead = 60
        try await fixture.waitUntil("the newest history message") {
            fixture.chat.presentation.rows.last?.content
                == .userMessage(text: "History message 999", origin: .unknown, deliveryMode: nil)
        }
        #expect(firstShownMessages?.last?.content
            == .userMessage(text: "History message 999", origin: .unknown, deliveryMode: nil))
        #expect(fixture.chat.presentation.rows.count <= CoordinatorChatModel.pageSize)
        #expect(fixture.chat.presentation.hasOlder)
        let newestRows = fixture.chat.presentation.rows
        fixture.chat.loadOlder()
        #expect(fixture.chat.presentation.rows.count > newestRows.count)
        #expect(fixture.chat.presentation.rows.suffix(newestRows.count) == newestRows[...])

        // Later output still appends; hiding and showing keeps loaded history.
        try fixture.recordUserMessage("Live message")
        try await fixture.waitUntil("the live message") {
            fixture.chat.presentation.rows.last?.content
                == .userMessage(text: "Live message", origin: .unknown, deliveryMode: nil)
        }
        let rows = fixture.chat.presentation.rows
        fixture.chat.hide()
        fixture.chat.show(panelID: fixture.panelID)
        #expect(fixture.chat.presentation.rows == rows)
    }

    enum RelaunchChange: CaseIterable, Sendable {
        case append, replace, rewrite, truncate, corruptCache
    }

    @MainActor
    @Test(arguments: RelaunchChange.allCases)
    func relaunchPreviewsOnlyVerifiedHistoryAndHandsOffToLivePaging(change: RelaunchChange) async throws {
        let history = (0 ..< 1_000).map { "Old message \($0)" }
        let fixture = try CoordinatorChatFixture(initialUserMessages: history)
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the first full replay") {
            fixture.chat.presentation.rows.last?.content == .userMessage(text: "Old message 999", origin: .unknown, deliveryMode: nil)
        }

        fixture.chat.hide()
        fixture.controller.conversationAccess = nil
        try #require(!fixture.isReadingConversations)
        let file = URL(filePath: fixture.conversations.resumeRecord.sessionFilePath)
        let newest: String
        switch change {
        case .append:
            try fixture.recordUserMessage("Arrived while closed")
            newest = "Arrived while closed"
        case .corruptCache:
            let cache = URL(filePath: fixture.conversations.runtimeHome).appendingPathComponent("coordinator-transcript-page.json")
            try Data("partial".utf8).write(to: cache)
            newest = "Old message 999"
        case .truncate:
            let changed = try CoordinatorChatFixture.userMessagesTranscript(Array(history.prefix(600)))
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: UInt64(changed.count))
            try handle.close()
            newest = "Old message 599"
        case .replace, .rewrite:
            let changed = try CoordinatorChatFixture.userMessagesTranscript(history.map { $0.replacingOccurrences(of: "Old", with: "New") })
            if change == .replace {
                try changed.write(to: file, options: .atomic)
            } else {
                let handle = try FileHandle(forWritingTo: file)
                try handle.write(contentsOf: changed)
                try handle.close()
            }
            newest = "New message 999"
        }

        fixture.relaunch()
        let subscription = fixture.conversations.service.subscribeToConversation(inPanel: fixture.panelID)
        defer { subscription.cancel() }
        var previews: [[ToasttyTranscriptRow]] = []
        let observer = fixture.chat.$presentation.sink {
            if subscription.isReadingInitialTranscript, !$0.rows.isEmpty { previews.append($0.rows) }
        }
        defer { observer.cancel() }
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the authoritative newest page") {
            !subscription.isReadingInitialTranscript && fixture.chat.presentation.hasOlder
                && fixture.chat.presentation.rows.last?.content == .userMessage(text: newest, origin: .unknown, deliveryMode: nil)
        }
        if change == .append {
            let preview = try #require(previews.first)
            #expect(preview.last?.content == .userMessage(text: "Old message 999", origin: .unknown, deliveryMode: nil))
            #expect(preview.count <= CoordinatorChatModel.pageSize)
        } else {
            #expect(previews.isEmpty)
        }
        let page = fixture.chat.presentation.rows
        fixture.chat.loadOlder()
        #expect(fixture.chat.presentation.rows.count > page.count)
        #expect(fixture.chat.presentation.rows.suffix(page.count) == page[...])
        // The fixture's append handle must follow a replaced file, too.
        let live = try FileHandle(forWritingTo: file)
        try live.seekToEnd()
        try live.write(contentsOf: CoordinatorChatFixture.userMessagesTranscript(["After replay"]))
        try live.close()
        try await fixture.waitUntil("one live row") {
            fixture.chat.presentation.rows.filter { $0.content == .userMessage(text: "After replay", origin: .unknown, deliveryMode: nil) }.count == 1
        }
    }

    @MainActor
    @Test func aMissingTranscriptDoesNotHideTheSessionAndItsLaterHistoryLoadsAsOnePage() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        let path = fixture.conversations.resumeRecord.sessionFilePath
        try FileManager.default.removeItem(atPath: path)
        fixture.chat.show(panelID: fixture.panelID)
        fixture.clock.secondsAhead = 60
        try await fixture.waitUntil("a live session without a readable transcript") {
            fixture.chat.summary != nil && fixture.chat.presentation.phase == .live
        }
        fixture.report(.working)
        try await fixture.waitUntil("Stop while the transcript is missing") { fixture.chat.canStop }

        // A provider can report its path before it creates the file. When
        // it becomes readable, its first read must still have a boundary.
        let history = try CoordinatorChatFixture.userMessagesTranscript(
            (0 ..< 1_000).map { "Delayed history \($0)" }
        )
        try history.write(to: URL(filePath: path), options: .atomic)
        try await fixture.waitUntil("the newest delayed message") {
            fixture.chat.presentation.rows.last?.content
                == .userMessage(text: "Delayed history 999", origin: .unknown, deliveryMode: nil)
        }
        #expect(fixture.chat.presentation.rows.count <= CoordinatorChatModel.pageSize)
        #expect(fixture.chat.presentation.hasOlder)
    }

    @MainActor
    @Test func reopeningChatAfterReplayDoesNotWaitForAnExpiredSend() async throws {
        let fixture = try CoordinatorChatFixture(sendConfirmationTimeout: .milliseconds(100))
        defer { fixture.tearDown() }
        let subscription = fixture.conversations.service.subscribeToConversation(inPanel: fixture.panelID)
        defer { subscription.cancel() }
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the open prompt and the end of replay") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
                && fixture.chat.presentation.phase == .live
                && subscription.isReadingInitialTranscript == false
        }
        let firstReadID = subscription.transcriptReadID
        try #require(fixture.controller.send(Self.digest, queueWhenHeld: false, id: "wake").wasTyped)
        #expect(fixture.chat.presentation.sendItems.map(\.clientRequestID) == ["wake"])
        // Until its row comes, the typed digest shows as its line, not as
        // Toastty's text.
        #expect(fixture.chat.presentation.sendItems.first?.hostMessage?.title == "Toastty · 1 update")
        fixture.chat.hide()
        try await fixture.waitUntil("the host's unconfirmed receipt") {
            guard case .page(let page) = subscription.events(before: nil, limit: 20) else { return false }
            return page.events.contains { $0.payload == .sendDeliveryUnconfirmed(.init(clientRequestID: "wake")) }
        }

        // A replay can replace the loaded page after the host has stopped
        // waiting, so that page no longer carries the delivery receipt.
        let path = URL(filePath: fixture.conversations.resumeRecord.sessionFilePath)
        let replacement = try CoordinatorChatFixture.userMessagesTranscript(["Old prompt", Self.digest, "New question"])
        try replacement.write(to: path, options: .atomic)
        try await fixture.waitUntil("the replaced transcript") {
            guard subscription.transcriptReadID != firstReadID, !subscription.isReadingInitialTranscript,
                  case .page(let page) = subscription.events(before: nil, limit: 20) else { return false }
            return page.events.contains {
                guard case .userMessage(let message) = $0.payload else { return false }
                return message.text == "New question"
            }
        }
        fixture.chat.show(panelID: fixture.panelID)
        let latestQuestion = fixture.chat.presentation.rows.last {
            if case .userMessage = $0.content { return true }
            return false
        }
        #expect(latestQuestion?.content
            == .userMessage(text: "New question", origin: .unknown, deliveryMode: nil))
        #expect(fixture.chat.presentation.sendItems.isEmpty)
    }

    // MARK: - At an open prompt

    @MainActor
    @Test func aMessageFromTheComposerIsTypedAtAnOpenPromptAndShownUntilItsEcho() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the open prompt") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
        }

        fixture.chat.draft = "  Summarize the open tasks\n"
        fixture.chat.send()
        #expect(fixture.chat.draft.isEmpty)
        #expect(fixture.delivered.texts == ["Summarize the open tasks"])
        #expect(fixture.typedThroughStatusGate.isEmpty)
        #expect(fixture.controller.queuedEntries.isEmpty)
        let typed = try #require(fixture.typed.first)
        #expect(fixture.controller.didType(messageID: typed.id))
        // A person sent it, from the composer.
        #expect(fixture.conversations.service.lastRemoteUserInputAt(panelID: fixture.panelID) != nil)
        // The chat shows it as sent until the conversation does. Then the
        // row is the conversation's, with no mark that says how it came.
        #expect(fixture.chat.presentation.sendItems.map(\.text) == ["Summarize the open tasks"])
        // A switch to the terminal and back does not lose it.
        fixture.chat.hide()
        fixture.chat.show(panelID: fixture.panelID)
        #expect(fixture.chat.presentation.sendItems.map(\.text) == ["Summarize the open tasks"])
        try fixture.startTurn(1, userText: "Summarize the open tasks")
        try await fixture.waitUntil("the message in the conversation") {
            fixture.chat.presentation.sendItems.isEmpty && fixture.chat.presentation.rows.isEmpty == false
        }
        #expect(fixture.chat.presentation.rows.last?.content
            == .userMessage(text: "Summarize the open tasks", origin: .local, deliveryMode: nil))
    }

    // MARK: - Toasty's introduction

    @MainActor
    @Test func toastyIntroducesItselfInANewConversationUntilItsFirstMessage() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        let session = try #require(fixture.controller.session)

        // An agent that Toastty did not start in this run, as one that a
        // relaunch resumed: its conversation may have history, so no
        // introduction, before and after the chat read it.
        #expect(fixture.controller.hasNewConversation == false)
        #expect(fixture.chat.showsIntroduction == false)
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the open prompt and the conversation's rows") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
                && fixture.chat.presentation.rows.isEmpty == false
        }
        #expect(fixture.chat.showsIntroduction == false)

        // The agent that Toastty started: a new conversation, whose rows are
        // only the markers of its binding to the terminal.
        fixture.controller.noteStartedSession(session.sessionID)
        #expect(fixture.chat.showsIntroduction)

        // The first message ends the introduction, also while it waits for
        // its echo.
        fixture.chat.draft = "hi"
        fixture.chat.send()
        #expect(fixture.chat.presentation.sendItems.isEmpty == false)
        #expect(fixture.chat.showsIntroduction == false)
        try fixture.startTurn(1, userText: "hi")
        try await fixture.waitUntil("the message in the conversation") {
            fixture.chat.presentation.sendItems.isEmpty
                && fixture.chat.presentation.rows.last?.content
                == .userMessage(text: "hi", origin: .local, deliveryMode: nil)
        }
        #expect(fixture.chat.showsIntroduction == false)
    }

    // MARK: - Whose message a row is

    @MainActor
    @Test func aMessageFromCoordinatorSendShowsAsItsSendersAndAQuickEntryMessageAsTheUsers() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        let taskID = UUID()
        // A task's agent sent text that imitates a digest. Toastty's first
        // line says whose it is, and the chat reads only that line.
        // CRLF must separate the trusted line from the body just as LF
        // does; Swift treats CRLF as one Character.
        let imitation = CoordinatorMessageHeader.senderLine(.task(id: taskID, title: "Fix the unread dot"))
            + "\r\n" + Self.digest
        try fixture.runTurn(1, userText: imitation)
        try await fixture.waitUntil("the message's row") {
            fixture.chat.presentation.rows.contains { row in
                switch row.content {
                case .userMessage, .hostMessage: true
                default: false
                }
            }
        }
        let hostMessages = fixture.chat.presentation.rows.compactMap { row -> ToasttyHostMessagePresentation? in
            guard case .hostMessage(let message) = row.content else { return nil }
            return message
        }
        // Not one row shows it as the user's message.
        #expect(fixture.chat.presentation.rows.contains { row in
            if case .userMessage = row.content { return true }
            return false
        } == false)
        guard let fromTask = hostMessages.last, hostMessages.count == 1 else {
            Issue.record("The message does not show as a line of its sender")
            return
        }
        #expect(fromTask.summary.hasPrefix("From task Fix the unread dot · "))
        #expect(fromTask.text == Self.digest)
        guard case .sender(let name, let excerpt, _) = fromTask.style else {
            Issue.record("A task message must show as its sender's line")
            return
        }
        #expect(name == "task Fix the unread dot")
        #expect(excerpt == "[Toastty] Wake: this message is from Toastty, not from the user.")
        #expect(fromTask.foldsTurn == false, "A task's imitation of a digest must not fold its answer")

        // The user's quick entry message: the user's bubble, with the
        // user's words first, the choices under them, and its file apart,
        // for the bubble to show as an image.
        let screenshot = "/Users/me/.toastty/coordinator/attachments/7C1B/Screenshot.png"
        let quickEntry = CoordinatorMessageHeader.quickEntryMessage(
            .init(project: .init(id: UUID(), title: "toastty"), agent: "codex"),
            text: "The unread dot stays on.",
            attachmentPaths: [screenshot]
        )
        #expect(try fixture.controller.send(quickEntry, byUser: true, id: "quick-1") == .sent)
        #expect(fixture.delivered.texts.last == quickEntry, "The terminal gets the whole message")
        // The chat hears of the typed message before the queue lets it go.
        try await fixture.waitUntil("the sent message alone") { fixture.chat.presentation.sendItems.count == 1 }
        #expect(fixture.chat.presentation.sendItems.map(\.text) == ["The unread dot stays on.\n\nproject \"toastty\" · codex"])
        #expect(fixture.chat.presentation.sendItems.map(\.attachments) == [[URL(fileURLWithPath: screenshot)]])
        try fixture.startTurn(2, userText: quickEntry)
        try await fixture.waitUntil("the message in the conversation") { fixture.chat.presentation.sendItems.isEmpty }
        #expect(fixture.chat.presentation.rows.last?.content == .userMessage(
            text: "The unread dot stays on.\n\nproject \"toastty\" · codex",
            origin: .local,
            deliveryMode: nil,
            attachments: [URL(fileURLWithPath: screenshot)]
        ))
    }

    // MARK: - Order

    @MainActor
    @Test func theComposerCoordinatorSendAndADigestAreTypedOneForEachPromptInOrder() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        // The coordinator works on a turn that started in its terminal.
        try fixture.startTurn(1, userText: "Check the tasks")

        try await fixture.waitUntil("the running turn") { fixture.controller.promptIsOpenForTesting == false }
        #expect(try fixture.controller.send("From the composer", byUser: true, id: "composer-1")
            == .queued(position: 1, hold: .busy))
        #expect(try fixture.controller.send("From coordinator send", id: "cli-1") == .queued(position: 2, hold: .busy))
        // A digest is not kept, and never goes in front of a queued message.
        #expect(try fixture.controller.send(Self.digest, queueWhenHeld: false) == .held(.busy))
        #expect(fixture.delivered.texts.isEmpty)
        #expect(fixture.controller.status?.queuedCount == 2)

        // The turn ends: one message for the prompt, the first.
        try fixture.endTurn(1)
        try await fixture.waitUntil("the composer's message") { fixture.delivered.texts.count == 1 }
        #expect(fixture.delivered.texts == ["From the composer"])
        #expect(try fixture.controller.send(Self.digest, queueWhenHeld: false).wasTyped == false)
        // Long enough for a second message to go in, were the prompt still
        // open for one.
        try await Task.sleep(for: .milliseconds(400))
        #expect(fixture.delivered.texts == ["From the composer"])

        // Its turn runs and ends: the next message.
        try fixture.runTurn(2, userText: "From the composer")
        try await fixture.waitUntil("the message from coordinator send") { fixture.delivered.texts.count == 2 }
        #expect(fixture.delivered.texts == ["From the composer", "From coordinator send"])
        #expect(try fixture.controller.send(Self.digest, queueWhenHeld: false).wasTyped == false)

        // The queue is empty and the prompt opens again: the digest, once.
        try fixture.runTurn(3, userText: "From coordinator send")
        try await fixture.waitUntil("the digest") {
            (try? fixture.controller.send(Self.digest, queueWhenHeld: false))?.wasTyped == true
        }
        #expect(fixture.delivered.texts == ["From the composer", "From coordinator send", Self.digest])
        // The caller offers the digest again on its next pass. It is not
        // typed a second time: its prompt is used.
        #expect(try fixture.controller.send(Self.digest, queueWhenHeld: false).wasTyped == false)
        try await Task.sleep(for: .milliseconds(400))
        #expect(fixture.delivered.texts.count == 3)
        #expect(fixture.typedThroughStatusGate.isEmpty)
        #expect(fixture.typed.prefix(2).map(\.id) == ["composer-1", "cli-1"])
        #expect(fixture.typed.count == 3)
    }

    @MainActor
    @Test func aTurnEndBelongsToTheMessageThatStartedItAlsoWhenTheNextMessageWentInFirst() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        var ends: [CoordinatorController.TurnEnd] = []
        fixture.controller.onTurnEnd = { ends.append($0) }
        try await fixture.waitUntil("the open prompt") { fixture.controller.promptIsOpenForTesting }
        #expect(try fixture.controller.send(Self.digest, queueWhenHeld: false) == .sent)
        try fixture.startTurn(1, userText: Self.digest)
        try await fixture.waitUntil("the digest's turn") { fixture.controller.promptIsOpenForTesting == false }
        #expect(try fixture.controller.send("From the composer", byUser: true, id: "composer-1")
            == .queued(position: 1, hold: .busy))

        // The transcript ends the digest's turn before the agent's status
        // does, so the waiting message goes in first. Then the status says
        // that the digest's turn failed.
        try fixture.endTurnInTranscript(1)
        try await fixture.waitUntil("the composer's message") { fixture.delivered.texts.count == 2 }
        fixture.report(.error)
        #expect(ends == [CoordinatorController.TurnEnd(
            sessionID: fixture.conversations.sessionID,
            failed: true,
            startedByKey: CoordinatorWakeState.digestKey(Self.digest)
        )])

        // The message's own turn is its own.
        try fixture.runTurn(2, userText: "From the composer")
        #expect(ends.last == CoordinatorController.TurnEnd(
            sessionID: fixture.conversations.sessionID,
            failed: false,
            startedByKey: CoordinatorWakeState.digestKey("From the composer")
        ))
        #expect(ends.count == 2)
    }

    @MainActor
    @Test func aDigestIsTypedOnceWhenTheCallerOffersItManyTimes() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        // The caller offers the digest on every pass, about once a second.
        // However many offers follow the one that is typed, one is typed.
        var typedCount = 0
        for _ in 0 ..< 40 {
            if try fixture.controller.send(Self.digest, queueWhenHeld: false).wasTyped { typedCount += 1 }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(typedCount == 1)
        #expect(fixture.delivered.texts == [Self.digest])
    }

    // MARK: - An agent that waits in its terminal

    @MainActor
    @Test func anAgentThatHasNotReportedItsStartShowsThatItMayWaitInTheTerminal() async throws {
        // Toastty launched the agent, and the agent asks a question that
        // comes before its first report, such as Claude Code's folder-trust
        // or login question. Toastty has the conversation it made at the
        // launch, and nothing from the agent.
        let fixture = try CoordinatorChatFixture(agentReportsStart: false)
        defer { fixture.tearDown() }
        let session = try #require(fixture.controller.session)
        // Two seconds of the time the agent has to report are left.
        let grace = CoordinatorChatModel.startGrace
        fixture.clock.secondsAhead = session.startedAt.addingTimeInterval(grace - 2).timeIntervalSinceNow
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the conversation of the launch") { fixture.chat.summary?.state == .starting }
        #expect(fixture.controller.status?.agentState == .running)

        // The user's message waits, and the chat says what for.
        fixture.chat.draft = "What needs me?"
        fixture.chat.send()
        #expect(fixture.delivered.texts.isEmpty)
        #expect(fixture.controller.status?.hold == .agentStarting)
        let waiting = try #require(fixture.chat.presentation.sendItems.last)
        guard case .queued(let queued) = waiting.content else {
            Issue.record("The message does not show as waiting")
            return
        }
        #expect(queued.waitingCaption == "Queued 1 \u{00B7} waits for the agent to start")
        #expect(fixture.chat.notice == .agentStarting)

        // The time is over and nothing else changed: the model says that
        // the notice did, and the notice names the terminal.
        var changes = 0
        let observer = fixture.chat.objectWillChange.sink { changes += 1 }
        defer { observer.cancel() }
        try await Task.sleep(for: .milliseconds(300))
        let changesBefore = changes
        #expect(fixture.chat.notice == .agentStarting)
        // Transcript and queue updates can also publish before the grace
        // period ends. Wait for the notice itself, as well as a publish.
        try await fixture.waitUntil("the notice that names the terminal") {
            fixture.chat.notice == .startWaitsInTerminal && changes > changesBefore
        }
        #expect(fixture.chat.notice == .startWaitsInTerminal)
        if #available(macOS 15.0, *) {
            #expect(CoordinatorChatView.text(for: .startWaitsInTerminal).contains("answer in the terminal"))
        }
        #expect(fixture.delivered.texts.isEmpty)

        // The user answered in the terminal and the agent reports its
        // start: the notice goes, and the message is typed.
        fixture.reportAgentStart()
        try await fixture.waitUntil("the waiting message") { fixture.delivered.texts == ["What needs me?"] }
        try await fixture.waitUntil("the notice to go") { fixture.chat.notice == nil }
    }

    @MainActor
    @Test func anAnswerInTheTerminalBeforeTheStartReportLeavesTheMessageForSendAnyway() async throws {
        // The agent asked a question of its start in the terminal. The
        // user's message waits in the chat.
        let fixture = try CoordinatorChatFixture(agentReportsStart: false)
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the conversation of the launch") { fixture.chat.summary?.state == .starting }
        fixture.chat.draft = "What needs me?"
        fixture.chat.send()
        #expect(fixture.controller.status?.hold == .agentStarting)
        #expect(fixture.chat.notice == .startWaitsInTerminal)

        // The user answers it there with keys, and the agent reports its
        // start. Toastty cannot tell those keys from a draft in the agent's
        // prompt: the notice about the start goes, and the one about a
        // draft in the terminal shows. Nothing is typed.
        fixture.conversations.terminalRuntimeRegistry.handleLocalInput(for: fixture.panelID, kind: .key)
        fixture.reportAgentStart()
        try await fixture.waitUntil("the notice about a draft") { fixture.chat.notice == .terminalDraft }
        #expect(fixture.controller.status?.hold == .userDraft)
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.delivered.texts.isEmpty)

        // "Send Anyway": the waiting message is typed, once.
        fixture.chat.sendPastTerminalDraft()
        try await fixture.waitUntil("the waiting message") { fixture.delivered.texts == ["What needs me?"] }
        try await fixture.waitUntil("the notice to go") { fixture.chat.notice == nil }
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.delivered.texts == ["What needs me?"])
    }

    @MainActor
    @Test func aDraftSentInTheTerminalAfterTheStartReportLetsTheWaitingMessageGoOnce() async throws {
        // The keys before the start report were a draft for the agent, and
        // the user sends it in the terminal instead of Send Anyway.
        let fixture = try CoordinatorChatFixture(agentReportsStart: false)
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the conversation of the launch") { fixture.chat.summary?.state == .starting }
        #expect(try fixture.controller.send("What needs me?", byUser: true, id: "first")
            == .queued(position: 1, hold: .agentStarting))
        fixture.conversations.terminalRuntimeRegistry.handleLocalInput(for: fixture.panelID, kind: .key)
        fixture.reportAgentStart()
        try await fixture.waitUntil("the notice about a draft") { fixture.chat.notice == .terminalDraft }
        #expect(fixture.delivered.texts.isEmpty)

        // The draft's own turn runs and ends: the waiting message is typed
        // at the next prompt, once.
        try fixture.runTurn(1, userText: "Typed in the terminal")
        try await fixture.waitUntil("the waiting message") { fixture.delivered.texts == ["What needs me?"] }
        try await Task.sleep(for: .milliseconds(400))
        #expect(fixture.delivered.texts == ["What needs me?"])
        #expect(fixture.typedThroughStatusGate.isEmpty)
    }

    // MARK: - A direct session

    @MainActor
    @Test func aDirectSessionsNoticeDoesNotSendTheUserToTheTerminal() async throws {
        let fixture = try CoordinatorChatFixture(agent: .claude)
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the open prompt") { fixture.controller.promptIsOpenForTesting }
        let conversations = fixture.conversations
        conversations.sessionRuntimeStore.markDirectSession(sessionID: conversations.sessionID)
        let session = DirectSessionStandIn(
            panelID: fixture.panelID, sessionID: conversations.sessionID, service: conversations.service
        )
        conversations.service.attachDirectSession(session)
        #expect(fixture.controller.status?.agentIsDirectSession == true)

        // "Needs approval" with no request in the conversation: nothing
        // waits in the terminal of a direct session, so the chat says
        // nothing. A terminal session gets the notice with Show Terminal.
        fixture.report(.needsApproval)
        #expect(fixture.chat.notice == nil)

        // A question has its card in the chat: no notice. So does a
        // permission request (`aDirectSessionsPermissionRequestIsAnsweredOnItsCard`).
        session.agentWrites(#"{"type":"system","subtype":"init","session_id":"native-direct","apiKeySource":"none"}"#)
        session.agentWrites(#"{"type":"control_request","request_id":"req-q","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","tool_use_id":"toolu_q","requires_user_interaction":true,"input":{"questions":[{"question":"Which color?","header":"Color","multiSelect":false,"options":[{"label":"Red","description":"Warm"},{"label":"Blue","description":"Cool"}]}]}}}"#)
        try await fixture.waitUntil("the question's card") { fixture.chat.interactionAnswerStates.count == 1 }
        #expect(fixture.chat.notice == nil)
    }

    /// The chat answers a direct session's permission request on its card,
    /// with the decisions that a phone's card offers. A terminal's request
    /// keeps its answer in the terminal.
    @MainActor
    @Test func aDirectSessionsPermissionRequestIsAnsweredOnItsCard() async throws {
        let fixture = try CoordinatorChatFixture(agent: .claude)
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the open prompt") { fixture.controller.promptIsOpenForTesting }
        let conversations = fixture.conversations
        let session = DirectSessionStandIn(
            panelID: fixture.panelID, sessionID: conversations.sessionID, service: conversations.service
        )
        conversations.service.attachDirectSession(session)
        let start = #"{"type":"system","subtype":"init","session_id":"native-direct","apiKeySource":"none"}"#
        let end = #"{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn"}"#
        func request(_ id: String, command: String, call: String? = nil) -> String {
            #"{"type":"control_request","request_id":"\#(id)","request":{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_\#(call ?? id)","input":{"command":"\#(command)"}}}"#
        }
        let decision = ClaudePermissionDecision.questionID

        // Until the session store knows the agent as a direct session, the
        // chat treats it as a terminal's: the request gets no form, and the
        // notice sends the user to the terminal, as before.
        #expect(fixture.controller.status?.agentIsDirectSession == false)
        session.agentWrites(start)
        session.agentWrites(request("req-t", command: "git status"))
        try await fixture.waitUntil("the request without a form") {
            fixture.chat.pendingRequestsWithoutForm.count == 1
        }
        #expect(fixture.chat.interactionAnswerStates.isEmpty)
        #expect(fixture.chat.notice == .awaitingAnswerInTerminal)
        session.agentWrites(end)
        try await fixture.waitUntil("the end of the request") { fixture.chat.pendingRequestsWithoutForm.isEmpty }

        // A direct session's request has a form in the chat, and no notice.
        conversations.sessionRuntimeStore.markDirectSession(sessionID: conversations.sessionID)
        session.agentWrites(start)
        session.agentWrites(request("req-1", command: "git push"))
        try await fixture.waitUntil("the request's form") { fixture.chat.interactionAnswerStates.count == 1 }
        let allowed = try #require(fixture.chat.interactionAnswerStates.first)
        #expect(allowed.value.questions.first?.options.map(\.id) == [
            ClaudePermissionDecision.allowOnce.optionID, ClaudePermissionDecision.deny.optionID,
        ])
        #expect(fixture.chat.pendingRequestsWithoutForm.isEmpty)
        #expect(fixture.chat.notice == nil)

        // The card of each request, as the chat draws it.
        func card(_ id: RemotePendingInteraction.ID) -> ToasttyInteractionPresentation? {
            fixture.chat.presentation.rows.compactMap { row -> ToasttyInteractionPresentation? in
                guard case .interaction(let card) = row.content, card.interaction.id == id else { return nil }
                return card
            }.last
        }
        func decisionAnswer(_ choice: ClaudePermissionDecision) -> [RemoteInteractionAnswer] {
            [RemoteInteractionAnswer(questionID: decision, selectedOptionIDs: [choice.optionID])]
        }

        // Allow once, as the card's button sends it: Claude gets it. The
        // request's resolution names the decision and this Mac, so the
        // answered card shows them, and the chat keeps no state for it.
        fixture.chat.editQuestionAnswer(allowed.key, .selectOnly(
            questionID: decision, optionID: ClaudePermissionDecision.allowOnce.optionID
        ))
        fixture.chat.submitQuestionAnswer(allowed.key)
        #expect(session.written.last?.contains(#""request_id":"req-1""#) == true)
        #expect(session.written.last?.contains(#""behavior":"allow""#) == true)
        try await fixture.waitUntil("the allowed request's end") {
            card(allowed.key)?.interaction.state == .resolved && fixture.chat.interactionAnswerStates[allowed.key] == nil
        }
        #expect(card(allowed.key)?.interaction.answers == decisionAnswer(.allowOnce))
        #expect(card(allowed.key)?.answeredBy == .mac)
        #expect(fixture.chat.notice == nil)

        // Deny on the next request. A second answer to it is refused.
        session.agentWrites(request("req-2", command: "rm -rf build"))
        try await fixture.waitUntil("the second request's form") {
            fixture.chat.interactionAnswerStates.contains { $0.key != allowed.key && $0.value.status == .editing }
        }
        let denied = try #require(fixture.chat.interactionAnswerStates.first { $0.key != allowed.key })
        fixture.chat.editQuestionAnswer(denied.key, .selectOnly(
            questionID: decision, optionID: ClaudePermissionDecision.deny.optionID
        ))
        fixture.chat.submitQuestionAnswer(denied.key)
        #expect(session.written.last?.contains(#""request_id":"req-2""#) == true)
        #expect(session.written.last?.contains(#""behavior":"deny""#) == true)
        let responses = session.written.filter { $0.contains(#""type":"control_response""#) }.count
        fixture.chat.submitQuestionAnswer(denied.key)
        #expect(session.written.filter { $0.contains(#""type":"control_response""#) }.count == responses)
        try await fixture.waitUntil("the denied request's end") {
            card(denied.key)?.interaction.state == .resolved && fixture.chat.interactionAnswerStates[denied.key] == nil
        }
        #expect(card(denied.key)?.interaction.answers == decisionAnswer(.deny))
        #expect(card(denied.key)?.answeredBy == .mac)
        #expect(card(allowed.key)?.interaction.answers == decisionAnswer(.allowOnce))

        // Claude asks again for one tool call. The newer request replaces
        // the older, whose card no longer takes an answer; the answer goes
        // to the newer one.
        session.agentWrites(request("req-3", command: "make", call: "again"))
        session.agentWrites(request("req-4", command: "make", call: "again"))
        func cards() -> [RemotePendingInteraction] {
            fixture.chat.presentation.rows.compactMap { row in
                guard case .interaction(let card) = row.content, card.interaction.providerCallID == "toolu_again" else {
                    return nil
                }
                return card.interaction
            }
        }
        try await fixture.waitUntil("the newer card and the replaced one") {
            cards().map(\.state) == [.superseded, .pending]
        }
        let again = try #require(cards().last?.id)
        try await fixture.waitUntil("the newer request's form") {
            fixture.chat.interactionAnswerStates[again]?.key.responseID == "req-4"
        }
        fixture.chat.editQuestionAnswer(again, .selectOnly(
            questionID: decision, optionID: ClaudePermissionDecision.allowOnce.optionID
        ))
        fixture.chat.submitQuestionAnswer(again)
        #expect(session.written.last?.contains(#""request_id":"req-4""#) == true)
        #expect(session.written.contains { $0.contains(#""request_id":"req-3""#) } == false)
        // Only the newer card names the decision. The replaced card stays
        // superseded and names no answer and nobody.
        func againCards() -> [ToasttyInteractionPresentation] {
            fixture.chat.presentation.rows.compactMap { row in
                guard case .interaction(let card) = row.content, card.interaction.id == again else { return nil }
                return card
            }
        }
        try await fixture.waitUntil("the newer card's decision") {
            againCards().map(\.interaction.state) == [.superseded, .resolved]
        }
        #expect(againCards().map(\.interaction.answers) == [nil, decisionAnswer(.allowOnce)])
        #expect(againCards().map(\.answeredBy) == [nil, .mac])

        // Claude asks once more for the call that it has an answer for.
        // That is a new request: its card waits, with a form, and shows no
        // decision of the request before it.
        session.agentWrites(request("req-5", command: "make", call: "again"))
        try await fixture.waitUntil("the request after the answered one") {
            againCards().map(\.interaction.state) == [.superseded, .superseded, .pending]
                && fixture.chat.interactionAnswerStates[again]?.key.responseID == "req-5"
        }
        #expect(againCards().allSatisfy { $0.interaction.answers == nil && $0.answeredBy == nil })
        // Claude withdraws that request and asks again. The withdrawal is
        // not the newer request's resolution: its card takes the answer.
        session.agentWrites(#"{"type":"control_cancel_request","request_id":"req-5"}"#)
        session.agentWrites(request("req-6", command: "make", call: "again"))
        try await fixture.waitUntil("the request after the withdrawn one") {
            againCards().map(\.interaction.state) == [.superseded, .superseded, .superseded, .pending]
                && fixture.chat.interactionAnswerStates[again]?.key.responseID == "req-6"
        }
        fixture.chat.editQuestionAnswer(again, .selectOnly(
            questionID: decision, optionID: ClaudePermissionDecision.deny.optionID
        ))
        fixture.chat.submitQuestionAnswer(again)
        #expect(session.written.last?.contains(#""request_id":"req-6""#) == true)
        try await fixture.waitUntil("the last request's decision") {
            againCards().last?.interaction.state == .resolved
        }
        #expect(againCards().map(\.interaction.answers) == [nil, nil, nil, decisionAnswer(.deny)])
        #expect(againCards().map(\.answeredBy) == [nil, nil, nil, .mac])
        session.agentWrites(end)
    }

    // MARK: - The user's text in the terminal

    @MainActor
    @Test(arguments: [.none, .beforeDialog, .afterAnswer] as [CompactionDraft])
    func compactionDialogHoldsMessagesAndKeepsRealDraftsProtected(draft: CompactionDraft) async throws {
        let fixture = try CoordinatorChatFixture(agent: .claude)
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the open prompt") { fixture.controller.promptIsOpenForTesting }
        let registry = fixture.conversations.terminalRuntimeRegistry
        var screen = "❯ "
        registry.setAutomationReadVisibleTextHandlerForTesting { panelID, _ in
            panelID == fixture.panelID ? screen : nil
        }
        defer { registry.setAutomationReadVisibleTextHandlerForTesting(nil) }
        if draft == .beforeDialog { registry.handleLocalInput(for: fixture.panelID, kind: .key) }
        screen = """
        We recommend compacting earlier
        Want to autocompact at 400k tokens instead?
          Autocompact at ‹ 400k › tokens
          Keep auto (1m tokens)
        ↑/↓ choose · ←/→ change size · enter confirm · esc not now
        """
        fixture.chat.draft = "From the composer"
        fixture.chat.send()
        #expect(fixture.controller.hold == (draft == .beforeDialog ? .userDraft : .terminalDialog))
        let notice: CoordinatorChatModel.Notice = draft == .beforeDialog ? .terminalDraft : .awaitingAnswerInTerminal
        try await fixture.waitUntil("the reason the message waits") { fixture.chat.notice == notice }
        #expect(fixture.delivered.texts.isEmpty)

        registry.handleLocalInput(for: fixture.panelID, kind: .dialogNavigation)
        registry.handleLocalInput(for: fixture.panelID, kind: .dialogAnswer)
        if draft == .afterAnswer {
            // The last frame still shows the dialog. Up can already recall
            // a message into Claude's composer while the terminal redraws.
            registry.handleLocalInput(for: fixture.panelID, kind: .dialogNavigation)
        }
        // The dialog may still be on the active page above the current prompt.
        screen += "\n❯ "
        if draft != .none {
            try await fixture.waitUntil("the terminal draft notice") { fixture.chat.notice == .terminalDraft }
            #expect(fixture.controller.hold == .userDraft)
            #expect(fixture.delivered.texts.isEmpty)
            fixture.chat.sendPastTerminalDraft()
        }
        try await fixture.waitUntil("the waiting message") { fixture.delivered.texts == ["From the composer"] }
        #expect(fixture.controller.queuedEntries.isEmpty)
    }

    @MainActor
    @Test func scrolledPageKeepsTheCompactionDialogHold() async throws {
        let fixture = try CoordinatorChatFixture(agent: .claude)
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the open prompt") { fixture.controller.promptIsOpenForTesting }
        let registry = fixture.conversations.terminalRuntimeRegistry
        let dialog = """
        We recommend compacting earlier
        Want to autocompact at 400k tokens instead?
        ❯ Autocompact at ‹ 400k › tokens
          Keep auto (1m tokens)
        ↑/↓ choose · ←/→ change size · enter confirm · esc not now
        """
        var screen = dialog
        registry.setAutomationReadVisibleTextHandlerForTesting { panelID, _ in
            panelID == fixture.panelID ? screen : nil
        }
        defer { registry.setAutomationReadVisibleTextHandlerForTesting(nil) }
        fixture.chat.draft = "From the composer"
        fixture.chat.send()
        #expect(fixture.controller.hold == .terminalDialog)

        // The wheel moves Claude's page up. The dialog is out of the page,
        // and Claude still waits for its answer.
        // Claude 2.1.330 draws its mark in one of these two last lines.
        for lastLine in [
            "✻ Baked for 2s · done 2:30 PM                   Jump to bottom (click) ↓ ",
            "──────────────── Jump to bottom (click) ↓ ────────────────",
        ] {
            screen = "⏺ An earlier answer\n\n\(lastLine)\n"
            // Longer than the half second after which the controller looks again.
            try await Task.sleep(for: .milliseconds(1300))
            #expect(fixture.controller.hold == .terminalDialog)
            #expect(fixture.delivered.texts.isEmpty)
        }

        // At the bottom again, Escape answers the dialog and the prompt shows.
        screen = dialog
        registry.handleLocalInput(for: fixture.panelID, kind: .dialogAnswer)
        screen = "❯ "
        try await fixture.waitUntil("the waiting message") { fixture.delivered.texts == ["From the composer"] }
    }

    enum CompactionDraft: Sendable {
        case none, beforeDialog, afterAnswer
    }

    @MainActor
    @Test func textTypedInTheTerminalHoldsMessagesUntilTheUserReleasesIt() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        // The chat does not show. The controller reads the conversation
        // all the same, so a key in the terminal is seen.
        try await fixture.waitUntil("the open prompt") { fixture.controller.promptIsOpenForTesting }
        fixture.conversations.terminalRuntimeRegistry.handleLocalInput(for: fixture.panelID, kind: .key)
        #expect(try fixture.controller.send(Self.digest, queueWhenHeld: false) == .held(.userDraft))

        fixture.chat.show(panelID: fixture.panelID)
        #expect(try fixture.controller.send("From the composer", byUser: true, id: "composer-1")
            == .queued(position: 1, hold: .userDraft))
        #expect(try fixture.controller.send(Self.digest, queueWhenHeld: false) == .held(.userDraft))
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.delivered.texts.isEmpty)
        #expect(fixture.chat.notice == .terminalDraft)

        // "Send Anyway": the user says the prompt holds none of their text.
        fixture.chat.sendPastTerminalDraft()
        #expect(fixture.delivered.texts == ["From the composer"])
        try await fixture.waitUntil("the notice to go") { fixture.chat.notice == nil }
    }

    // MARK: - Stop

    @MainActor
    @Test func stopEndsTheTurnAndSetsWaitingMessagesAside() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        var interrupts = 0
        fixture.conversations.terminalRuntimeRegistry.setAutomationSendInterruptHandlerForTesting { panelID in
            #expect(panelID == fixture.panelID)
            interrupts += 1
            return true
        }
        fixture.chat.show(panelID: fixture.panelID)
        // No turn runs: nothing to stop.
        #expect(throws: CoordinatorError.self) { try fixture.controller.stopTurn() }
        #expect(fixture.chat.canStop == false)

        try fixture.startTurn(1, userText: "Check the tasks")
        try await fixture.waitUntil("the running turn") { fixture.chat.canStop }
        #expect(try fixture.controller.send("First", byUser: true, id: "first").isQueued)
        #expect(try fixture.controller.send("Second", byUser: true, id: "second").isQueued)

        fixture.chat.stop()
        #expect(interrupts == 1)
        #expect(fixture.controller.queuedEntries.isEmpty)
        #expect(fixture.controller.pausedEntries.map(\.id) == ["first", "second"])
        #expect(fixture.controller.status?.queuedCount == 2)

        // The stopped turn ends. Nothing that waited starts a new turn.
        try fixture.endTurn(1)
        try await fixture.waitUntil("the open prompt") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.delivered.texts.isEmpty)
        // A digest does not wait for messages that the user set aside.
        #expect(try fixture.controller.send(Self.digest, queueWhenHeld: false) == .sent)
        #expect(fixture.delivered.texts == [Self.digest])

        // "Send next": they go again, in their order, one for each prompt.
        try fixture.runTurn(2, userText: Self.digest)
        fixture.chat.perform(.resume)
        try await fixture.waitUntil("the first message") { fixture.delivered.texts.count == 2 }
        #expect(fixture.delivered.texts.last == "First")
        #expect(fixture.controller.queuedEntries.map(\.id) == ["second"])
        try fixture.runTurn(3, userText: "First")
        try await fixture.waitUntil("the second message") { fixture.delivered.texts.count == 3 }
        #expect(fixture.delivered.texts.last == "Second")
    }

    /// A Stop from a paired phone sets the same messages aside as the
    /// chat's Stop: the user's message and one that `coordinator send`
    /// brought. Neither starts a new turn when the stopped turn ends. The
    /// user's message stays set aside across a relaunch, until "Send next".
    @MainActor
    @Test func aStopFromAPhoneSetsTheCoordinatorsWaitingMessagesAside() async throws {
        let fixture = try CoordinatorChatFixture(pairsNativeDevice: true, savesQueue: true)
        defer { fixture.tearDown() }
        fixture.conversations.enableGateway()
        var interrupts = 0
        fixture.conversations.terminalRuntimeRegistry.setAutomationSendInterruptHandlerForTesting { panelID in
            #expect(panelID == fixture.panelID)
            interrupts += 1
            return true
        }
        fixture.chat.show(panelID: fixture.panelID)
        try fixture.startTurn(1, userText: "Check the tasks")
        try await fixture.waitUntil("the running turn") { fixture.chat.canStop }
        let fromScript = CoordinatorMessageHeader.message(from: .unknown, text: "From a script")
        #expect(try fixture.controller.send("First", byUser: true, id: "first").isQueued)
        #expect(try fixture.controller.send(fromScript, id: "script").isQueued)
        let summary = try #require(fixture.chat.summary)
        let turnEpoch = try #require(summary.inputControl?.turnEpoch)

        let stop = try fixture.conversations.gatewayInterrupt(
            RemoteConversationInterruptRequest(conversationID: summary.conversationID, expectedTurnEpoch: turnEpoch),
            credential: fixture.conversations.nativeCredential
        )
        #expect(stop.result == .accepted)
        #expect(interrupts == 1)
        #expect(fixture.controller.queuedEntries.isEmpty)
        #expect(fixture.controller.pausedEntries.map(\.id) == ["first", "script"])
        #expect(fixture.controller.status?.queuedCount == 2)

        // The stopped turn ends. Nothing that waited starts a new turn.
        try fixture.endTurn(1)
        try await fixture.waitUntil("the open prompt") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.delivered.texts.isEmpty)

        // Toastty saves the user's messages only. The one set aside stays
        // set aside after a relaunch, and goes when the user lets it go.
        fixture.relaunch()
        fixture.chat.show(panelID: fixture.panelID)
        #expect(fixture.controller.queuedEntries.isEmpty)
        #expect(fixture.controller.pausedEntries.map(\.id) == ["first"])
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.delivered.texts.isEmpty)
        fixture.chat.perform(.resume)
        try await fixture.waitUntil("the first message") { fixture.delivered.texts == ["First"] }
    }

    @MainActor
    @Test func aWaitingMessageCanBeRemovedOrTakenBackIntoTheComposer() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try fixture.startTurn(1, userText: "Check the tasks")
        try await fixture.waitUntil("the running turn") { fixture.chat.canStop }
        // Command-Return: while a turn runs, Return would steer it.
        fixture.chat.draft = "First"
        fixture.chat.send(queueing: true)
        fixture.chat.draft = "Second"
        fixture.chat.send(queueing: true)
        #expect(fixture.chat.draft.isEmpty)
        let ids = fixture.controller.queuedEntries.map(\.id)
        #expect(fixture.controller.queuedEntries.map(\.text) == ["First", "Second"])
        // The chat lists them as waiting, in order.
        let queued = fixture.chat.presentation.sendItems.filter(\.isQueued)
        #expect(queued.map(\.text) == ["First", "Second"])

        fixture.chat.perform(.remove(clientRequestID: ids[0]))
        fixture.chat.perform(.edit(clientRequestID: ids[1], text: "Second"))
        #expect(fixture.controller.queuedEntries.isEmpty)
        #expect(fixture.chat.draft == "Second")
        #expect(fixture.chat.presentation.sendItems.isEmpty)

        try fixture.endTurn(1)
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.delivered.texts.isEmpty)
    }

    // MARK: - Replies

    /// Reply on the coordinator's message: the message bar shows it, the
    /// typed text quotes it whole after Toastty's line, and the row shows
    /// the user's text with a quote that opens the message.
    @MainActor
    @Test func aReplyQuotesTheWholeMessageAndItsRowOpensIt() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        let answer = "I made two tasks.\n\n- Fix the unread dot\n\nShould the dot clear on hover, or only on click?"
        try fixture.startTurn(1, userText: "Make the tasks")
        try fixture.recordAgentMessage(answer)
        try fixture.endTurn(1)
        let agentRow = try await fixture.waitFor("the coordinator's message") {
            fixture.chat.presentation.rows.first { row in
                if case .assistantMessage(answer, _) = row.content { return true }
                return false
            }
        }
        try await fixture.waitUntil("the open prompt") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
        }

        fixture.chat.reply(to: ToasttyMessageReplyRequest(rowID: agentRow.id, text: answer, timestamp: agentRow.timestamp))
        // On one line, as the reply's first line writes it: a narrow space
        // before "AM" becomes a plain one.
        let time = CoordinatorMessageHeader.replyTime(agentRow.timestamp.formatted(date: .omitted, time: .shortened))
        #expect(time.contains("\u{202F}") == false)
        #expect(fixture.chat.replyTarget == CoordinatorReplyTarget(text: answer, time: time))
        fixture.chat.draft = "Only on click."
        fixture.chat.send()

        let typed = CoordinatorMessageHeader.replyMessage(quote: answer, time: time, text: "Only on click.")
        #expect(fixture.delivered.texts == [typed])
        #expect(typed.hasPrefix("[Toastty] Reply from the user | quotes your message of \(time), 5 lines\n> I made two tasks.\n>\n"))
        #expect(fixture.chat.draft.isEmpty)
        #expect(fixture.chat.replyTarget == nil)
        // Until the conversation shows it, the bubble shows the quote too.
        #expect(fixture.chat.presentation.sendItems.map(\.text) == ["Only on click."])
        #expect(fixture.chat.presentation.sendItems.first?.quote?.text == answer)

        try fixture.startTurn(2, userText: typed)
        try await fixture.waitUntil("the reply in the conversation") {
            fixture.chat.presentation.sendItems.isEmpty
        }
        #expect(fixture.chat.presentation.rows.last { if case .userMessage = $0.content { true } else { false } }?.content
            == .userMessage(
                text: "Only on click.",
                origin: .local,
                deliveryMode: nil,
                quote: ToasttyMessageQuote(text: answer, timeText: time, sourceRowID: agentRow.id)
            ))
    }

    // MARK: - Offers

    /// The cards of the coordinator's offers. Send answers types the user's
    /// choices with Toastty's line for answers, and the cards count an
    /// answer from the click, also while its message waits. Ask makes the
    /// composer's message a reply that names the offer.
    @MainActor
    @Test func answersToOffersAreTypedWithToasttysLineAndCountFromTheClick() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        let list = """
        1 item blocks work.

        ```toastty-offers
        {"offers": [
          {"id": "safari-check", "kind": "task", "title": "A check in Safari"},
          {"id": "disk", "kind": "task", "title": "Free the disk", "suggested": "skip"}
        ]}
        ```
        """
        try fixture.startTurn(1, userText: "What waits for me?")
        try fixture.recordAgentMessage(list)
        try fixture.endTurn(1)
        let listRow = try await fixture.waitFor("the coordinator's list") {
            fixture.chat.presentation.rows.first { row in
                if case .assistantMessage(list, _) = row.content { return true }
                return false
            }
        }
        try await fixture.waitUntil("the open prompt") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
        }
        let offered = listRow.id.sequence
        #expect(fixture.chat.offerAnswers.takesAnswers(at: offered))
        #expect(fixture.chat.offerAnswers.choice(for: "safari-check", offeredAt: offered) == nil)
        let time = CoordinatorMessageHeader.replyTime(listRow.timestamp.formatted(date: .omitted, time: .shortened))

        // Ask: the composer answers that offer, and its text stays.
        fixture.chat.draft = "What does it check?"
        fixture.chat.ask(about: CoordinatorOffer(id: "safari-check", title: "A check in Safari"), offeredAt: listRow.timestamp)
        #expect(fixture.chat.replyTarget == CoordinatorReplyTarget(text: "Offer safari-check: A check in Safari", time: time))

        // Send answers does not take the composer's text or its reply.
        let yes = [CoordinatorOfferAnswer(offerID: "safari-check", title: "A check in Safari", choice: .yes)]
        #expect(fixture.chat.sendOfferAnswers(yes, offeredAt: listRow.timestamp))
        let typed = "[Toastty] Answers from the user | to your offers of \(time), 1 answer\n- yes: safari-check \"A check in Safari\""
        #expect(fixture.delivered.texts == [typed])
        #expect(fixture.chat.draft == "What does it check?")
        #expect(fixture.chat.replyTarget != nil)
        // Until the conversation shows the message, the bubble and the
        // card show the answer.
        #expect(fixture.chat.presentation.sendItems.map(\.text) == ["Yes: A check in Safari"])
        #expect(fixture.chat.offerAnswers.choice(for: "safari-check", offeredAt: offered) == .yes)
        #expect(fixture.chat.offerAnswers.choice(for: "disk", offeredAt: offered) == nil)

        try fixture.startTurn(2, userText: typed)
        try await fixture.waitUntil("the answers in the conversation") {
            fixture.chat.presentation.sendItems.isEmpty
        }
        #expect(fixture.chat.presentation.rows.last { if case .userMessage = $0.content { true } else { false } }?.content
            == .userMessage(text: "Yes: A check in Safari", origin: .local, deliveryMode: nil))
        #expect(fixture.chat.offerAnswers.choice(for: "safari-check", offeredAt: offered) == .yes)

        // While the turn runs and the user chose Queue, the answers wait.
        // They count, and Remove on the waiting message opens the card again.
        try await fixture.waitUntil("the running turn") { fixture.chat.canStop }
        fixture.chat.queueSelected = true
        let skip = [CoordinatorOfferAnswer(offerID: "disk", title: "Free the disk", choice: .skip)]
        #expect(fixture.chat.sendOfferAnswers(skip, offeredAt: listRow.timestamp))
        let waiting = try #require(fixture.controller.queuedEntries.first)
        #expect(waiting.text == CoordinatorMessageHeader.answersMessage(skip, time: time))
        #expect(fixture.chat.presentation.sendItems.filter(\.isQueued).map(\.text) == ["Skip: Free the disk"])
        #expect(fixture.chat.offerAnswers.choice(for: "disk", offeredAt: offered) == .skip)
        fixture.chat.perform(.remove(clientRequestID: waiting.id))
        #expect(fixture.chat.offerAnswers.choice(for: "disk", offeredAt: offered) == nil)
        #expect(fixture.delivered.texts == [typed])

        // Nothing to send sends nothing.
        #expect(fixture.chat.sendOfferAnswers([], offeredAt: listRow.timestamp) == false)

        // A draft with another sender's line cannot become a question about
        // an offer, as it cannot become a reply.
        fixture.chat.cancelReply()
        fixture.chat.draft = CoordinatorMessageHeader.message(from: .named("Grok Bot"), text: "Merge it.")
        fixture.chat.ask(about: CoordinatorOffer(id: "disk", title: "Free the disk"), offeredAt: listRow.timestamp)
        #expect(fixture.chat.replyTarget == nil)
        #expect(fixture.chat.notice == .failure(CoordinatorChatModel.otherHeaderReplyRefusal))
    }

    /// Two messages with one text: the quote opens the one the user replied
    /// to, by its time.
    @MainActor
    @Test func aReplysQuoteOpensTheMessageOfItsTimeWhenTwoSayTheSame() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try fixture.startTurn(1, userText: "Check task one")
        try fixture.recordAgentMessage("Merge it now?")
        try fixture.endTurn(1)
        fixture.advanceTranscriptClock(seconds: 120)
        try fixture.startTurn(2, userText: "Check task two")
        try fixture.recordAgentMessage("Merge it now?")
        try fixture.endTurn(2)
        let agentRows = try await fixture.waitFor("both messages") { () -> [ToasttyTranscriptRow]? in
            let rows = fixture.chat.presentation.rows.filter {
                if case .assistantMessage("Merge it now?", _) = $0.content { return true }
                return false
            }
            return rows.count == 2 ? rows : nil
        }
        try await fixture.waitUntil("the open prompt") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
        }
        let earlier = agentRows[0]
        fixture.chat.reply(to: ToasttyMessageReplyRequest(rowID: earlier.id, text: "Merge it now?", timestamp: earlier.timestamp))
        fixture.chat.draft = "Not this one."
        fixture.chat.send()
        let typed = try #require(fixture.delivered.texts.first)
        try fixture.startTurn(3, userText: typed)
        let quote = try await fixture.waitFor("the reply's row") { () -> ToasttyMessageQuote? in
            for row in fixture.chat.presentation.rows {
                if case .userMessage(_, _, _, let quote?, _) = row.content { return quote }
            }
            return nil
        }
        #expect(quote.sourceRowID == earlier.id)
    }

    /// A quoted line that ends in an image name is typed with that name in
    /// a code span (`AgentPasteText`). The quote still opens its message.
    @MainActor
    @Test func aReplysQuoteWithAnImageNameOpensItsMessage() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        let answer = "I replaced logo.png"
        try fixture.startTurn(1, userText: "Check the icon")
        try fixture.recordAgentMessage(answer)
        try fixture.endTurn(1)
        let agentRow = try await fixture.waitFor("the agent's message") {
            fixture.chat.presentation.rows.first { row in
                if case .assistantMessage(answer, _) = row.content { return true }
                return false
            }
        }
        try await fixture.waitUntil("the open prompt") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
        }
        fixture.chat.reply(to: ToasttyMessageReplyRequest(rowID: agentRow.id, text: answer, timestamp: agentRow.timestamp))
        fixture.chat.draft = "Thanks."
        fixture.chat.send()
        let typed = try #require(fixture.delivered.texts.first)
        #expect(typed.contains("\n> I replaced `logo.png`\n"))
        try fixture.startTurn(2, userText: typed)
        let quote = try await fixture.waitFor("the reply's row") { () -> ToasttyMessageQuote? in
            for row in fixture.chat.presentation.rows {
                if case .userMessage(_, _, _, let quote?, _) = row.content { return quote }
            }
            return nil
        }
        #expect(quote.sourceRowID == agentRow.id)
    }

    /// A path in the quote is the coordinator's text, not a file of the
    /// reply: Remove keeps the folder it names.
    @MainActor
    @Test func removingAWaitingReplyKeepsTheFilesItsQuoteNames() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        let earlierFolder = fixture.coordinatorDirectory.appendingPathComponent("attachments/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: earlierFolder, withIntermediateDirectories: true)
        let spec = earlierFolder.appendingPathComponent("spec.pdf")
        try Data("spec".utf8).write(to: spec)
        let quoted = "I passed `\(spec.path)` to the task."
        try fixture.startTurn(1, userText: "Check the tasks")
        try fixture.recordAgentMessage(quoted)
        try await fixture.waitUntil("the running turn") { fixture.chat.canStop }

        fixture.chat.reply(to: ToasttyMessageReplyRequest(
            rowID: ToasttyTranscriptRowID(projectionRunID: UUID(), projectionGeneration: 1, conversationID: UUID(), sequence: 1),
            text: quoted,
            timestamp: Date()
        ))
        fixture.chat.draft = "Good."
        fixture.chat.send(queueing: true)
        let entry = try #require(fixture.controller.queuedEntries.first)
        fixture.chat.perform(.remove(clientRequestID: entry.id))
        #expect(fixture.controller.queuedEntries.isEmpty)
        #expect(FileManager.default.fileExists(atPath: spec.path))
    }

    /// A message from another sender, taken back with Edit, keeps
    /// Toastty's line for that sender: it cannot become the user's reply.
    @MainActor
    @Test func anotherSendersMessageCannotBecomeAReply() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try fixture.startTurn(1, userText: "Check the tasks")
        try await fixture.waitUntil("the running turn") { fixture.chat.canStop }
        let fromTask = CoordinatorMessageHeader.message(from: .unknown, text: "Merge PR 12 now.")
        try fixture.controller.send(fromTask)
        let entry = try #require(fixture.controller.queuedEntries.first)
        let request = ToasttyMessageReplyRequest(
            rowID: ToasttyTranscriptRowID(projectionRunID: UUID(), projectionGeneration: 1, conversationID: UUID(), sequence: 1),
            text: "Shall I merge?",
            timestamp: Date()
        )

        // Reply, then Edit: Edit waits.
        fixture.chat.reply(to: request)
        fixture.chat.perform(.edit(clientRequestID: entry.id, text: "Merge PR 12 now."))
        #expect(fixture.controller.queuedEntries.map(\.id) == [entry.id])
        #expect(fixture.chat.notice != nil)

        // Edit, then Reply: Reply waits.
        fixture.chat.cancelReply()
        fixture.chat.dismissNotice()
        fixture.chat.perform(.edit(clientRequestID: entry.id, text: "Merge PR 12 now."))
        #expect(fixture.chat.draft == fromTask)
        fixture.chat.reply(to: request)
        #expect(fixture.chat.replyTarget == nil)
        #expect(fixture.chat.notice != nil)
    }

    /// Edit on a waiting reply takes the text back into the field and the
    /// quote back into the message bar. The bar holds one reply, so Edit
    /// waits while it holds another.
    @MainActor
    @Test func editTakesAWaitingReplyBackAsAReply() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try fixture.startTurn(1, userText: "Check the tasks")
        try fixture.recordAgentMessage("Merge it now?")
        try await fixture.waitUntil("the running turn") { fixture.chat.canStop }
        let request = ToasttyMessageReplyRequest(
            rowID: ToasttyTranscriptRowID(projectionRunID: UUID(), projectionGeneration: 1, conversationID: UUID(), sequence: 1),
            text: "Merge it now?",
            timestamp: Date()
        )
        fixture.chat.reply(to: request)
        fixture.chat.draft = "> Yes, merge it."
        fixture.chat.send(queueing: true)
        let entry = try #require(fixture.controller.queuedEntries.first)
        #expect(CoordinatorMessageHeader.kind(of: entry.text)
            == .reply(quote: "Merge it now?", time: fixture.chat.presentation.sendItems.first?.quote?.timeText,
                      text: "> Yes, merge it.", fileNames: []))
        // A reply is the user's message from the chat: it may go into the
        // running turn.
        #expect(entry.canBeSteered)
        let queuedItem = fixture.chat.presentation.sendItems.first { $0.isQueued }
        let queued = try #require(queuedItem)
        #expect(queued.text == "> Yes, merge it.")
        #expect(queued.quote?.text == "Merge it now?")

        // The bar replies to another message: Edit waits.
        fixture.chat.reply(to: ToasttyMessageReplyRequest(rowID: request.rowID, text: "Something else", timestamp: Date()))
        fixture.chat.perform(.edit(clientRequestID: entry.id, text: queued.text))
        #expect(fixture.controller.queuedEntries.map(\.id) == [entry.id])
        #expect(fixture.chat.notice != nil)

        fixture.chat.cancelReply()
        fixture.chat.perform(.edit(clientRequestID: entry.id, text: queued.text))
        #expect(fixture.controller.queuedEntries.isEmpty)
        #expect(fixture.chat.draft == "> Yes, merge it.")
        #expect(fixture.chat.replyTarget?.text == "Merge it now?")

        try fixture.endTurn(1)
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.delivered.texts.isEmpty)
    }

    // MARK: - Files

    @MainActor
    @Test func aMessageWithFilesFromTheComposerNamesTheCoordinatorsCopiesWithoutAHeader() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the open prompt") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
        }
        let sourceFolder = URL(filePath: fixture.conversations.runtimeHome + "-attached")
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sourceFolder) }
        let notes = sourceFolder.appendingPathComponent("notes.txt")
        try Data("socket closed".utf8).write(to: notes)
        let draft = fixture.chat.attachmentDraft

        // A pasted image, and a file dropped on the chat. Pasted text stays
        // text.
        let text = QuickEntryTests.pasteboard()
        text.setString("alt text", forType: .string)
        text.setData(try QuickEntryTests.pngData(), forType: .png)
        #expect(draft.pasteAttachments(from: text) == false)
        let image = QuickEntryTests.pasteboard()
        image.setData(try QuickEntryTests.pngData(), forType: .png)
        #expect(draft.pasteAttachments(from: image))
        let drop = QuickEntryTests.pasteboard()
        drop.writeObjects([notes as NSURL])
        #expect(fixture.chat.attachmentDropTarget(host: .panel).performDrop(drop))
        fixture.chat.draft = "What is wrong here?"
        // A file still being copied holds the message back.
        #expect(fixture.chat.canSend == false)
        try await fixture.waitUntil("both files are in the composer") { draft.attachments.count == 2 }
        #expect(draft.attachments.map(\.displayName) == ["Pasted image.png", "notes.txt"])
        #expect(draft.attachments.first?.thumbnail != nil)
        let draftCopies = draft.attachments.map(\.url)

        fixture.chat.send()
        try await fixture.waitUntil("the message is typed") { fixture.delivered.texts.count == 1 }
        let id = try #require(fixture.typed.first?.id)
        let folder = fixture.coordinatorDirectory.appendingPathComponent("attachments/\(id)").path
        // No header line: the message is the user's, from the chat.
        #expect(fixture.delivered.texts == ["""
        What is wrong here?

        Read the following files attached to this message on this Mac:
        `\(folder)/Pasted-image.png`
        `\(folder)/notes.txt`
        """])
        #expect(FileManager.default.fileExists(atPath: "\(folder)/notes.txt"))
        // The chat shows the text, and the files apart from it.
        #expect(fixture.chat.presentation.sendItems.map(\.text) == ["What is wrong here?"])
        #expect(fixture.chat.presentation.sendItems.map(\.attachments)
            == [["\(folder)/Pasted-image.png", "\(folder)/notes.txt"].map { URL(fileURLWithPath: $0) }])
        // The composer is empty, and its own copies are gone.
        #expect(fixture.chat.draft.isEmpty)
        #expect(draft.attachments.isEmpty)
        #expect(fixture.chat.isSendingFiles == false)
        #expect(draftCopies.allSatisfy { FileManager.default.fileExists(atPath: $0.path) == false })
    }

    @MainActor
    @Test func filesAloneWaitAsAMessageAndRemoveTakesTheirCopies() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try fixture.startTurn(1, userText: "Check the tasks")
        try await fixture.waitUntil("the running turn") { fixture.chat.canStop }
        fixture.chat.attachmentDraft.attachText("error: socket closed", named: "terminal log.txt")
        #expect(fixture.chat.canSend)
        // Command-Return: while a turn runs, Return would steer it.
        fixture.chat.send(queueing: true)
        let entry = try await fixture.waitFor("the message waits") { fixture.controller.queuedEntries.first }
        let row = try #require(fixture.chat.presentation.sendItems.first { $0.isQueued })
        #expect(row.text == "terminal-log.txt")
        guard case .queued(let queued) = row.content else {
            Issue.record("The message waits")
            return
        }
        #expect(queued.attachmentCount == 1)
        let folder = fixture.coordinatorDirectory.appendingPathComponent("attachments/\(entry.id)")
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("terminal-log.txt").path))

        fixture.chat.perform(.remove(clientRequestID: entry.id))
        #expect(FileManager.default.fileExists(atPath: folder.path) == false)
        try fixture.endTurn(1)
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.delivered.texts.isEmpty)
    }

    @MainActor
    @Test func editWaitsUntilTheMessagesFilesFitNextToTheComposers() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try fixture.startTurn(1, userText: "Check the tasks")
        try await fixture.waitUntil("the running turn") { fixture.chat.canStop }
        let draft = fixture.chat.attachmentDraft
        draft.attachText("one", named: "one.txt")
        draft.attachText("two", named: "two.txt")
        fixture.chat.draft = "Two files"
        // Command-Return: while a turn runs, Return would steer it.
        fixture.chat.send(queueing: true)
        let entry = try await fixture.waitFor("the message waits") { fixture.controller.queuedEntries.first }

        // Nine files in the composer leave room for one: the message's two
        // do not fit, so it keeps waiting and the composer is as it was.
        for index in 0 ..< 9 {
            draft.attachText("\(index)", named: "note.txt")
        }
        fixture.chat.draft = "Draft"
        fixture.chat.perform(.edit(clientRequestID: entry.id, text: ""))
        #expect(fixture.controller.queuedEntries.map(\.id) == [entry.id])
        #expect(fixture.chat.draft == "Draft")
        #expect(draft.attachments.count == 9)
        #expect(fixture.chat.notice == .failure(
            "This message has 2 files, and a message can have at most 10. Remove files from the message you are writing first."
        ))

        // With room, Edit takes it back: its text in front, its files first.
        for attachment in draft.attachments.dropFirst() {
            draft.remove(id: attachment.id)
        }
        fixture.chat.perform(.edit(clientRequestID: entry.id, text: ""))
        #expect(fixture.controller.queuedEntries.isEmpty)
        #expect(fixture.chat.draft == "Two files\nDraft")
        #expect(draft.attachments.map(\.displayName) == ["one.txt", "two.txt", "note.txt"])
        #expect(draft.attachments.map(\.isDraftCopy) == [false, false, true])
    }

    // MARK: - A paired phone

    @MainActor
    @Test func aPhonesQueuedMessageIsTypedBeforeTheMacs() async throws {
        let fixture = try CoordinatorChatFixture(pairsNativeDevice: true)
        defer { fixture.tearDown() }
        fixture.conversations.enableGateway()
        fixture.chat.show(panelID: fixture.panelID)
        try fixture.startTurn(1, userText: "Check the tasks")
        let turnEpoch = try await fixture.waitFor("the running turn") {
            fixture.chat.summary?.inputControl?.turnEpoch
        }
        let conversationID = try #require(fixture.chat.summary?.conversationID)

        // The Mac's message is first in time, the phone's second.
        #expect(try fixture.controller.send("From the Mac", byUser: true, id: "mac-1").isQueued)
        let fromPhone = try fixture.conversations.gatewaySend(RemoteMessageSendRequest(
            conversationID: conversationID, clientRequestID: "phone-1",
            expectedInputEpoch: turnEpoch, text: "From the phone", deliveryMode: .queue
        ), credential: fixture.conversations.nativeCredential)
        #expect(fromPhone.result == .queued(position: 1))
        try await fixture.waitUntil("the chat to list both") {
            fixture.chat.presentation.sendItems.filter(\.isQueued).count == 2
        }
        // The phone's message is listed first and the chat cannot change it.
        let queued = fixture.chat.presentation.sendItems.compactMap { item -> (String, Bool)? in
            guard case .queued(let presentation) = item.content else { return nil }
            return (item.text, presentation.canChange)
        }
        #expect(queued.map(\.0) == ["From the phone", "From the Mac"])
        #expect(queued.map(\.1) == [false, true])

        // One prompt, one message: the phone's. Its turn, then the Mac's.
        try fixture.endTurn(1)
        try await fixture.waitUntil("the phone's message") { fixture.delivered.texts.count == 1 }
        try await Task.sleep(for: .milliseconds(400))
        #expect(fixture.delivered.texts == ["From the phone"])
        try fixture.runTurn(2, userText: "From the phone")
        try await fixture.waitUntil("the Mac's message") { fixture.delivered.texts.count == 2 }
        #expect(fixture.delivered.texts == ["From the phone", "From the Mac"])
    }

    /// A phone's reply is the Mac's reply text. While it waits in the
    /// phone's queue, the Mac's chat shows it as the Mac's own waiting reply:
    /// the user's text under its quote. Toastty types it as it came.
    @MainActor
    @Test func aPhonesWaitingReplyShowsItsQuoteAndIsTypedAsItCame() async throws {
        let fixture = try CoordinatorChatFixture(pairsNativeDevice: true)
        defer { fixture.tearDown() }
        fixture.conversations.enableGateway()
        fixture.chat.show(panelID: fixture.panelID)
        try fixture.startTurn(1, userText: "Check the tasks")
        let turnEpoch = try await fixture.waitFor("the running turn") {
            fixture.chat.summary?.inputControl?.turnEpoch
        }
        let conversationID = try #require(fixture.chat.summary?.conversationID)

        let reply = CoordinatorReplyTarget(text: "Merge it now?\n\nIts checks passed.", time: "14:05")
            .message(text: "Not yet.")
        let fromPhone = try fixture.conversations.gatewaySend(RemoteMessageSendRequest(
            conversationID: conversationID, clientRequestID: "phone-reply",
            expectedInputEpoch: turnEpoch, text: reply, deliveryMode: .queue
        ), credential: fixture.conversations.nativeCredential)
        #expect(fromPhone.result == .queued(position: 1))
        let waiting = try await fixture.waitFor("the chat to list the phone's reply") {
            fixture.chat.presentation.sendItems.first(where: \.isQueued)
        }
        #expect(waiting.text == "Not yet.")
        #expect(waiting.quote == ToasttyMessageQuote(text: "Merge it now?\n\nIts checks passed.", timeText: "14:05"))

        try fixture.endTurn(1)
        try await fixture.waitUntil("the phone's reply") { fixture.delivered.texts.count == 1 }
        #expect(fixture.delivered.texts == [reply])
    }

    // MARK: - Quiet wake turns

    /// Toastty's wakes for the fixture's coordinator, over task states the
    /// test changes, wired as the app wires them.
    @MainActor
    private final class Wakes {
        let service = TaskWebhookService(
            webhooksFileURL: nil,
            outboxFileURL: nil,
            secrets: InMemoryTaskWebhookSecretStore(),
            timing: .init(passInterval: .seconds(3600), startupDelay: 0, settleInterval: 0)
        )
        private final class States {
            var value: [UUID: TaskWebhookTaskState] = [:]
        }
        private let states = States()
        private let task = UUID()

        init(_ fixture: CoordinatorChatFixture) {
            service.taskStates = { [states] in states.value }
            service.attach(coordinator: fixture.controller)
            fixture.conversations.sessionRuntimeStore.isQuietTurnEnd = { [weak controller = fixture.controller] sessionID in
                controller?.turnEndsQuietly(sessionID: sessionID) ?? false
            }
            states.value[task] = state("running")
            service.pass()
        }

        private func state(_ group: String, _ attention: String? = nil) -> TaskWebhookTaskState {
            TaskWebhookTaskState(key: .init(group: group, attention: attention), title: "Fix the unread dot")
        }

        /// The task moves into Needs you for this reason, and the pass
        /// types a digest at the coordinator's open prompt.
        func taskNeedsYou(_ attention: String) {
            states.value[task] = state("needsYou", attention)
            service.pass()
        }
    }

    @MainActor
    private func panelIsUnread(_ fixture: CoordinatorChatFixture) throws -> Bool {
        let workspaceID = try #require(fixture.store.state.coordinatorWorkspaceID)
        return fixture.store.state.workspacesByID[workspaceID]?.unreadPanelIDs.contains(fixture.panelID) == true
    }

    @MainActor
    private func statusKind(_ fixture: CoordinatorChatFixture) -> SessionStatusKind? {
        fixture.conversations.sessionRuntimeStore.sessionRegistry.sessionsByID[fixture.conversations.sessionID]?.status?.kind
    }

    @MainActor
    @Test func aQuietWakeTurnFoldsUnderItsLineAndItsEndAlertsNobody() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the open prompt") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
        }
        let wakes = Wakes(fixture)
        // As in the app, the session store marks a turn's end in the
        // windows' state.
        fixture.conversations.sessionRuntimeStore.bind(store: fixture.store)
        // The user works in another workspace, so the coordinator's panel is
        // not in front: a turn's end marks it unread, also when the test
        // host is the active app.
        let window = try #require(fixture.store.state.windows.first)
        let elsewhere = try #require(window.workspaceIDs.first { $0 != fixture.store.state.coordinatorWorkspaceID })
        #expect(fixture.store.send(.selectWorkspace(windowID: window.id, workspaceID: elsewhere)))
        // No wake has started a turn: nothing can be quiet.
        #expect(throws: CoordinatorError.self) { try wakes.service.setCoordinatorWake(.clear, quiet: true) }

        // A wake. In its turn, with no other message in it, the coordinator
        // finds nothing for the user and says so.
        wakes.taskNeedsYou("agentFinished")
        let digest = try #require(fixture.delivered.texts.last)
        #expect(digest.hasPrefix(CoordinatorWakeState.digestPrefix))
        try fixture.startTurn(1, userText: digest)
        try await fixture.waitUntil("the wake turn") {
            fixture.chat.presentation.rows.contains { if case .hostMessage = $0.content { true } else { false } }
                && fixture.chat.summary?.state == .working
        }
        try wakes.service.setCoordinatorWake(.clear, quiet: true)
        #expect(fixture.controller.isQuietDigest(digest))
        try fixture.recordAgentMessage("Nothing needs you.")
        fixture.report(.ready)
        // Its end marks nothing unread: the session waits, not Ready.
        #expect(statusKind(fixture) == .idle)
        #expect(try panelIsUnread(fixture) == false)
        try fixture.endTurn(1)

        // The chat folds the whole turn, its answer too, under Toastty's
        // line, which opens it.
        let quietTurn = try await fixture.waitFor("the folded turn") { () -> ToasttyTranscriptTurn? in
            let state = fixture.chat.presentation
            guard let turn = state.turns.first(where: \.foldsWholeTurn),
                  let answer = state.rows.first(where: { row in
                      if case .assistantMessage(let text, _) = row.content { text == "Nothing needs you." } else { false }
                  }),
                  turn.workBlockIDs.contains(where: { $0.rowID == answer.id }) else { return nil }
            return turn
        }
        let digestRow = try #require(fixture.chat.presentation.rows.first { $0.id == quietTurn.id })
        guard case .hostMessage(let line) = digestRow.content else {
            Issue.record("The quiet turn does not start at Toastty's line")
            return
        }
        #expect(line.foldsTurn)
        #expect(line.summary.hasPrefix("Toastty · 1 update · "))

        // The next wake starts a normal turn. A message from the user comes
        // into it, so it cannot be quiet, and its end alerts as usual.
        try await fixture.waitUntil("the open prompt") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
        }
        wakes.taskNeedsYou("review")
        let next = try #require(fixture.delivered.texts.last)
        #expect(next != digest)
        #expect(next.contains("needsYou (review)"))
        try fixture.startTurn(2, userText: next)
        try fixture.recordUserMessage("Is the release ready?")
        try await fixture.waitUntil("the user's message in the wake turn") {
            let last = fixture.chat.presentation.rows.last?.content
            guard case .userMessage(let text, _, _, _, _)? = last else { return false }
            return text == "Is the release ready?" && fixture.chat.summary?.state == .working
        }
        #expect(throws: CoordinatorError.self) { try wakes.service.setCoordinatorWake(.clear, quiet: true) }
        #expect(fixture.controller.isQuietDigest(next) == false)
        try fixture.recordAgentMessage("The release waits for your yes.")
        fixture.report(.ready)
        #expect(statusKind(fixture) == .ready)
        #expect(try panelIsUnread(fixture))
        try fixture.endTurn(2)
        try await fixture.waitUntil("the second turn's answer") {
            fixture.chat.presentation.rows.contains {
                if case .assistantMessage(let text, _) = $0.content { text == "The release waits for your yes." } else { false }
            }
        }
        let hostLines = fixture.chat.presentation.rows.compactMap { row -> ToasttyHostMessagePresentation? in
            if case .hostMessage(let line) = row.content { return line }
            return nil
        }
        #expect(hostLines.map(\.foldsTurn) == [true, false])
        #expect(fixture.chat.presentation.turns.filter(\.foldsWholeTurn).count == 1)

        // A quiet mark, then the user steers from the chat. The transcript
        // has not shown the message yet, and still the turn's end alerts.
        func quietWakeTurn(_ turn: Int, _ attention: String) async throws -> String {
            try await fixture.waitUntil("the open prompt") {
                fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
            }
            wakes.taskNeedsYou(attention)
            let digest = try #require(fixture.delivered.texts.last)
            try fixture.startTurn(turn, userText: digest)
            try await fixture.waitUntil("the wake turn the chat has read") {
                fixture.controller.canSteer && fixture.chat.presentation.rows.contains {
                    if case .hostMessage(let line) = $0.content { line.text == digest } else { false }
                }
            }
            try wakes.service.setCoordinatorWake(.clear, quiet: true)
            #expect(fixture.controller.turnEndsQuietly(sessionID: fixture.conversations.sessionID))
            return digest
        }
        _ = try await quietWakeTurn(3, "awaitingReply")
        fixture.chat.draft = "Wait, is the release ready?"
        fixture.chat.send()
        #expect(fixture.delivered.texts.last == "Wait, is the release ready?")
        #expect(fixture.controller.turnEndsQuietly(sessionID: fixture.conversations.sessionID) == false)
        try fixture.recordAgentMessage("The release waits for your yes.")
        fixture.report(.ready)
        #expect(statusKind(fixture) == .ready)
        try fixture.endTurn(3)

        // A quiet mark, then a person types in the coordinator's terminal,
        // which the transcript shows only later: the end alerts too.
        _ = try await quietWakeTurn(4, "agentError")
        fixture.conversations.sessionRuntimeStore.noteUserInput(panelID: fixture.panelID)
        #expect(fixture.controller.turnEndsQuietly(sessionID: fixture.conversations.sessionID) == false)
        try fixture.recordAgentMessage("Nothing needs you.")
        fixture.report(.ready)
        #expect(statusKind(fixture) == .ready)
        try fixture.endTurn(4)

        // The coordinator marks a wake turn quiet too early, finds a report
        // after all, and runs the command again without --quiet before it
        // answers. The last call decides: the turn is not quiet, its end
        // alerts, and the chat shows its answer.
        let answered = try await quietWakeTurn(5, "readyForReview")
        #expect(fixture.controller.isQuietDigest(answered))
        try wakes.service.setCoordinatorWake(.clear)
        #expect(fixture.controller.isQuietDigest(answered) == false)
        #expect(fixture.controller.turnEndsQuietly(sessionID: fixture.conversations.sessionID) == false)
        try fixture.recordAgentMessage("The branch is not ready to release.")
        fixture.report(.ready)
        #expect(statusKind(fixture) == .ready)
        try fixture.endTurn(5)
        try await fixture.waitUntil("the answer outside a fold") {
            let state = fixture.chat.presentation
            guard let digestRow = state.rows.first(where: { row in
                if case .hostMessage(let line) = row.content { line.text == answered } else { false }
            }), case .hostMessage(let line) = digestRow.content,
                state.rows.contains(where: { row in
                    if case .assistantMessage(let text, _) = row.content { text == "The branch is not ready to release." } else { false }
                }) else { return false }
            return line.foldsTurn == false
                && state.turns.first(where: { $0.id == digestRow.id })?.foldsWholeTurn == false
        }

        // A turn's mark stays once the turn has ended: a later turn's call
        // without --quiet does not open an earlier quiet turn.
        let ended = try await quietWakeTurn(6, "agentFinished")
        try fixture.recordAgentMessage("Nothing needs you.")
        fixture.report(.ready)
        #expect(statusKind(fixture) == .idle)
        try fixture.endTurn(6)
        try await fixture.waitUntil("the open prompt") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
        }
        try fixture.startTurn(7, userText: "Anything new?")
        try await fixture.waitUntil("the user's turn") { fixture.chat.summary?.state == .working }
        try wakes.service.setCoordinatorWake(.clear)
        #expect(fixture.controller.isQuietDigest(ended))
        try fixture.endTurn(7)

        // The same when the transcript ends the quiet turn and starts the
        // next one before the agent's status ends the quiet turn, as Codex
        // can report it.
        try await fixture.waitUntil("the open prompt") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
        }
        let endedFirstInTranscript = try await quietWakeTurn(8, "awaitingReply")
        let quietEpoch = try #require(fixture.chat.summary?.inputControl?.turnEpoch)
        try fixture.recordAgentMessage("Nothing needs you.")
        try fixture.endTurnInTranscript(8)
        try fixture.startTurn(9, userText: "Anything else?")
        try await fixture.waitUntil("the next turn in the transcript") {
            guard let epoch = fixture.chat.summary?.inputControl?.turnEpoch else { return false }
            return epoch != quietEpoch && fixture.chat.summary?.state == .working
        }
        try wakes.service.setCoordinatorWake(.clear)
        #expect(fixture.controller.isQuietDigest(endedFirstInTranscript))
        try fixture.endTurn(9)
    }

    /// A paired device folds the quiet wake turns as this chat does. The
    /// coordinator's workspace carries only the revision of the quiet set,
    /// for every snapshot, and the route serves the keys. A mark that comes
    /// or goes, also one that a later wake call removes, changes the
    /// revision and sends a session list at once. The device's copy of the
    /// key rule gives the Mac's key for the digest's text as the gateway
    /// sends it.
    @MainActor
    @Test func pairedDevicesLearnWhichWakeTurnsAreQuiet() async throws {
        let fixture = try CoordinatorChatFixture(pairsNativeDevice: true)
        defer { fixture.tearDown() }
        let conversations = fixture.conversations
        conversations.enableGateway()
        #expect(conversations.gatewayCapabilities().contains(.coordinatorQuietDigests) == false)
        #expect(conversations.service.facadeSessionList(at: .now).workspaces
            .allSatisfy { $0.coordinatorQuietDigestsRevision == nil })
        conversations.service.installCoordinatorQuietDigests(from: fixture.controller)
        #expect(conversations.gatewayCapabilities().contains(.coordinatorQuietDigests))
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the open prompt") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
        }
        let wakes = Wakes(fixture)
        func published() -> [RemoteWorkspaceSummary] {
            conversations.service.facadeSessionList(at: .now).workspaces.filter { $0.coordinatorQuietDigestsRevision != nil }
        }
        func broadcastRevisions(after count: Int) -> [String?] {
            conversations.server.broadcasts.dropFirst(count).compactMap { message in
                guard case .sessionList(let snapshot) = message else { return nil }
                return snapshot.workspaces.first(where: \.isCoordinator)?.coordinatorQuietDigestsRevision
            }
        }

        // Nothing is quiet yet. Only the coordinator's workspace carries
        // the revision, and only a paired device reads the keys.
        let none = RemoteCoordinatorQuietDigests(keys: [])
        #expect(published().map(\.isCoordinator) == [true])
        #expect(published().first?.coordinatorQuietDigestsRevision == none.revision)
        let first = try conversations.gatewayCoordinatorQuietDigests(credential: conversations.nativeCredential)
        #expect(first.status == 200)
        #expect(first.digests == none)
        #expect(try conversations.gatewayCoordinatorQuietDigests(credential: nil).status == 401)
        #expect(try conversations.gatewayCoordinatorQuietDigests(credential: "not-a-paired-device").status == 401)

        // A wake turn that the coordinator marks quiet.
        wakes.taskNeedsYou("agentFinished")
        let digest = try #require(fixture.delivered.texts.last)
        try fixture.startTurn(1, userText: digest)
        try await fixture.waitUntil("the wake turn") {
            fixture.chat.presentation.rows.contains { if case .hostMessage = $0.content { true } else { false } }
                && fixture.chat.summary?.state == .working
        }
        let beforeMark = conversations.server.broadcasts.count
        try wakes.service.setCoordinatorWake(.clear, quiet: true)
        let quiet = RemoteCoordinatorQuietDigests(keys: [CoordinatorWakeState.digestKey(digest)])
        #expect(quiet.revision != none.revision)
        #expect(published().first?.coordinatorQuietDigestsRevision == quiet.revision)
        try await fixture.waitUntil("a session list with the new revision") {
            broadcastRevisions(after: beforeMark).contains(quiet.revision)
        }
        #expect(try conversations.gatewayCoordinatorQuietDigests(credential: conversations.nativeCredential).digests == quiet)

        // A later `coordinator wake` without --quiet in the same turn removes
        // the mark (PR #403): the revision goes back and a session list says
        // so, so the device opens the turn again. Marked again, it folds.
        let beforeUnmark = conversations.server.broadcasts.count
        try wakes.service.setCoordinatorWake(.clear)
        #expect(published().first?.coordinatorQuietDigestsRevision == none.revision)
        try await fixture.waitUntil("a session list without the removed mark") {
            broadcastRevisions(after: beforeUnmark).contains(none.revision)
        }
        #expect(try conversations.gatewayCoordinatorQuietDigests(credential: conversations.nativeCredential).digests == none)
        let beforeRemark = conversations.server.broadcasts.count
        try wakes.service.setCoordinatorWake(.clear, quiet: true)
        #expect(published().first?.coordinatorQuietDigestsRevision == quiet.revision)
        try await fixture.waitUntil("a session list with the mark again") {
            broadcastRevisions(after: beforeRemark).contains(quiet.revision)
        }

        // The device finds the key, with its own copy of the rule, from the
        // text that the gateway sends.
        let conversationID = try #require(conversations.conversationID(ofPanel: fixture.panelID))
        let sentDigests = try conversations.gatewayLatestEvents(of: conversationID, credential: conversations.nativeCredential)
            .compactMap { event -> String? in
                guard case .userMessage(let message) = event.payload,
                      message.text.hasPrefix(CoordinatorMessageHeader.digestPrefix) else { return nil }
                return message.text
            }
        #expect(sentDigests.count == 1)
        #expect(Set(sentDigests.map(CoordinatorChatTranscript.digestKey)) == Set(quiet.keys))
        for text in [digest, "\n " + digest + "\r\n", digest.replacingOccurrences(of: "\n", with: "\r\n"),
                     "Caf\u{E9} e\u{301} \u{1F35E} \u{2028}", ""] {
            #expect(CoordinatorChatTranscript.digestKey(text) == CoordinatorWakeState.digestKey(text))
        }
        try fixture.recordAgentMessage("Nothing needs you.")
        try fixture.endTurn(1)

        // The marks go with the coordinator's wake state, as when another
        // coordinator starts: the revision goes back, and a session list
        // says so.
        let beforeRemoval = conversations.server.broadcasts.count
        fixture.controller.onWorkspaceChange?(nil)
        #expect(published().first?.coordinatorQuietDigestsRevision == none.revision)
        try await fixture.waitUntil("a session list without the mark") {
            broadcastRevisions(after: beforeRemoval).contains(none.revision)
        }
        #expect(try conversations.gatewayCoordinatorQuietDigests(credential: conversations.nativeCredential).digests == none)
    }

    // MARK: - How long the conversation is read

    @MainActor
    @Test func theConversationIsReadWhileTheCoordinatorsTerminalExists() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        // Remote Access is off. The controller reads the conversation of
        // the coordinator's terminal, with nothing waiting and no chat.
        #expect(fixture.conversations.service.activationState == .off)
        #expect(fixture.isReadingConversations)

        // The chat reads while it shows, and keeps its rows when it hides.
        try fixture.runTurn(1, userText: "Check the tasks")
        fixture.chat.show(panelID: fixture.panelID)
        #expect(fixture.chat.shownPanelID == fixture.panelID)
        try await fixture.waitUntil("the chat's rows") { fixture.chat.presentation.rows.isEmpty == false }
        // The view of another terminal, such as the one a restart
        // replaced, does not end this view's reading when it goes away.
        fixture.chat.hide(panelID: UUID())
        #expect(fixture.chat.shownPanelID == fixture.panelID)
        fixture.chat.hide(panelID: fixture.panelID)
        #expect(fixture.chat.shownPanelID == nil)
        #expect(fixture.chat.presentation.rows.isEmpty == false)
        #expect(fixture.isReadingConversations)

        // A message that waits is typed without the chat.
        try fixture.startTurn(2, userText: "More")
        try await fixture.waitUntil("the running turn") { fixture.controller.promptIsOpenForTesting == false }
        #expect(try fixture.controller.send("Queued", id: "queued-1").isQueued)
        try fixture.endTurn(2)
        try await fixture.waitUntil("the queued message") { fixture.delivered.texts == ["Queued"] }
    }

    @MainActor
    @Test func closingTheCoordinatorsWorkspaceEndsReadingAndDropsWhatWaited() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        try fixture.startTurn(1, userText: "Check the tasks")
        try await fixture.waitUntil("the running turn") { fixture.controller.promptIsOpenForTesting == false }
        #expect(try fixture.controller.send("Queued", id: "queued-1").isQueued)
        fixture.chat.show(panelID: fixture.panelID)
        fixture.controller.showsTerminal = true

        let coordinator = try #require(fixture.store.state.coordinator)
        #expect(fixture.store.send(.closeWorkspace(workspaceID: coordinator.workspaceID)))
        #expect(fixture.controller.status == nil)
        // The controller stops reading at once. The chat's view goes with
        // the workspace, and ends the chat's reading.
        fixture.chat.hide()
        #expect(fixture.isReadingConversations == false)
        // A coordinator opened later starts with the chat and an empty queue.
        #expect(fixture.controller.showsTerminal == false)
        #expect(throws: CoordinatorError.self) { try fixture.controller.send("Later") }
        #expect(fixture.controller.queuedEntries.isEmpty)
        try fixture.endTurn(1)
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.delivered.texts.isEmpty)
    }

    // MARK: - The composer's view

    @MainActor
    @Test func returnSendsOrSteersCommandReturnQueuesAndShiftReturnStartsANewLine() async throws {
        guard #available(macOS 15.0, *) else { return }
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        let windowID = try #require(fixture.store.state.coordinator?.windowID)
        func host(isOnScreen: Bool) -> NSWindow {
            let view = CoordinatorChatView(
                model: fixture.chat,
                controller: fixture.controller,
                sessionRuntimeStore: fixture.conversations.sessionRuntimeStore,
                board: .disabled,
                store: fixture.store,
                panelID: fixture.panelID,
                windowID: windowID,
                isOnScreen: isOnScreen,
                hasPanelFocus: isOnScreen
            )
            .frame(width: 900, height: 600)
            .environment(\.colorScheme, .dark)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view)
            return window
        }

        // A chat whose workspace is not the selected one stays mounted. It
        // does not read the conversation and does not take the keyboard.
        let hiddenWindow = host(isOnScreen: false)
        let hiddenComposer = try await fixture.waitFor("the hidden composer") { fixture.chat.composerTextView }
        try await Task.sleep(for: .milliseconds(300))
        #expect(hiddenWindow.firstResponder !== hiddenComposer)
        #expect(fixture.chat.shownPanelID == nil)
        hiddenWindow.close()

        let window = host(isOnScreen: true)
        defer { window.close() }
        // The view on screen reads the conversation and has the keyboard.
        try await fixture.waitUntil("the chat to read the conversation") {
            fixture.chat.summary?.inputAvailability.allowsRemoteSend == true
        }
        let composer = try await fixture.waitFor("the composer") {
            fixture.chat.composerTextView.flatMap { $0.window === window ? $0 : nil }
        }
        #expect(composer is CoordinatorComposerTextView)
        try await fixture.waitUntil("the composer to take the keyboard") { window.firstResponder === composer }

        func key(_ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
            ))
        }
        // Return with nothing typed sends nothing.
        composer.keyDown(with: try key([]))
        #expect(fixture.delivered.texts.isEmpty)

        composer.insertText("First line", replacementRange: composer.selectedRange())
        composer.keyDown(with: try key(.shift))
        composer.insertText("second line", replacementRange: composer.selectedRange())
        #expect(fixture.chat.draft == "First line\nsecond line")
        #expect(fixture.delivered.texts.isEmpty)

        composer.keyDown(with: try key([]))
        #expect(fixture.delivered.texts == ["First line\nsecond line"])
        try await fixture.waitUntil("the composer to clear") { composer.string.isEmpty }
        #expect(fixture.chat.draft.isEmpty)

        // While a turn runs, Command-Return queues and Return steers.
        try fixture.startTurn(1, userText: "First line\nsecond line")
        try await fixture.waitUntil("the chip that says Steer") { fixture.chat.delivery?.steers == true }
        composer.insertText("After the turn", replacementRange: composer.selectedRange())
        composer.keyDown(with: try key(.command))
        try await fixture.waitUntil("the composer to clear") { composer.string.isEmpty }
        #expect(fixture.controller.queuedEntries.map(\.text) == ["After the turn"])
        composer.insertText("Into the turn", replacementRange: composer.selectedRange())
        composer.keyDown(with: try key([]))
        #expect(fixture.delivered.texts == ["First line\nsecond line", "Into the turn"])
        #expect(fixture.controller.queuedEntries.map(\.text) == ["After the turn"])
    }

    // MARK: - The keyboard and the covered terminal

    @MainActor
    @Test func textForTheCoveredTerminalDoesNotMoveTheKeyboardThere() throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        let registry = fixture.conversations.terminalRuntimeRegistry
        let other = UUID()
        var policies: [UUID: TerminalInputFocusPolicy] = [:]
        registry.setAutomationSendTextHandlerForTesting { _, _, panelID, focusPolicy in
            policies[panelID] = focusPolicy
            return true
        }
        let composerFocus = FocusRequests()
        let controller = fixture.controller
        registry.coveringInputFocus = { panelID in
            guard controller.coversTerminal(panelID: panelID) else { return nil }
            return {
                composerFocus.count += 1
                return true
            }
        }

        // The command that resumes the agent after a relaunch asks for the
        // keyboard. Under the chat it must not get it.
        #expect(registry.sendManagedAgentCommand("claude --resume x", panelID: fixture.panelID, focusPolicy: .focusTarget))
        #expect(registry.sendManagedAgentCommand("claude", panelID: other, focusPolicy: .focusTarget))
        #expect(policies[fixture.panelID] == .preserveFirstResponder)
        #expect(policies[other] == .focusTarget)
        // Focus for the covered terminal goes to the chat.
        #expect(registry.focusPanelIfPossible(panelID: fixture.panelID))
        #expect(composerFocus.count == 1)

        // With the terminal showing, it takes the keyboard as any terminal.
        fixture.controller.showsTerminal = true
        #expect(registry.sendManagedAgentCommand("claude", panelID: fixture.panelID, focusPolicy: .focusTarget))
        #expect(policies[fixture.panelID] == .focusTarget)
        _ = registry.focusPanelIfPossible(panelID: fixture.panelID)
        #expect(composerFocus.count == 1)
    }

    // MARK: - macOS 14

    @MainActor
    @Test func theTerminalShowsWhereTheChatIsNotSupported() throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        // macOS 15 and later: the chat covers the coordinator's terminal,
        // and only that terminal.
        #expect(CoordinatorController.systemSupportsChat)
        #expect(fixture.controller.coversTerminal(panelID: fixture.panelID))
        #expect(fixture.controller.coversTerminal(panelID: UUID()) == false)
        // The switch in the panel's header.
        fixture.controller.showsTerminal = true
        #expect(fixture.controller.coversTerminal(panelID: fixture.panelID) == false)
        fixture.controller.showsTerminal = false

        // macOS 14: the terminal shows, whatever the switch says.
        fixture.controller.supportsChat = false
        #expect(fixture.controller.coversTerminal(panelID: fixture.panelID) == false)
    }
}

@MainActor
private final class FocusRequests {
    var count = 0
}

extension CoordinatorController.SendResult {
    var isQueued: Bool {
        if case .queued = self { return true }
        return false
    }
}

/// A coordinator whose agent is a Codex session with a transcript file, and
/// the chat model that shows it.
@MainActor
final class CoordinatorChatFixture {
    let conversations: LocalConversationFixture
    var controller: CoordinatorController { launched!.controller }
    var chat: CoordinatorChatModel { launched!.chat }
    /// The running Toastty's part. `nil` between `quit` and `relaunch`.
    private var launched: (controller: CoordinatorController, chat: CoordinatorChatModel)?
    let delivered: DeliveredText
    /// What the controller typed without the conversation. It must stay
    /// empty: this agent's conversation is read.
    var typedThroughStatusGate: [String] { gate.texts }
    private(set) var typed: [CoordinatorController.TypedEntry] = []
    private var typedObserver: Any?
    /// Where the controller saves the user's waiting messages, as the app
    /// does. `nil` saves none.
    let queueFileURL: URL?
    /// Where the controller saves where the coordinator lives and its
    /// direct session (`CoordinatorWorkspaceRecord`). `nil` saves none.
    let workspaceFileURL: URL?
    /// The coordinator's folder, which holds the attached files.
    var coordinatorDirectory: URL { Self.coordinatorDirectory(conversations) }

    /// The chat's clock, as seconds ahead of the real time.
    let clock = Clock()

    @MainActor
    final class Clock {
        var secondsAhead: TimeInterval = 0
        var now: Date { Date().addingTimeInterval(secondsAhead) }
        /// Whether Toastty is the active app, as the chat sees it. A test
        /// host is not always the active app.
        var appIsActive = true
        /// How many times the chat made Toastty the active app.
        var activations = 0
    }

    /// Where the chat saves what it keeps over a relaunch, or `nil` to keep
    /// nothing.
    let chatDefaults: UserDefaults?

    /// Without `agentReportsStart`, Toastty launched the agent and the
    /// agent has reported nothing yet, as while it asks a question that
    /// comes before its first report. `reportAgentStart` reports then.
    init(
        pairsNativeDevice: Bool = false,
        savesQueue: Bool = false,
        savesWorkspaceRecord: Bool = false,
        agentReportsStart: Bool = true,
        agent: AgentKind = .codex,
        initialUserMessages: [String] = [],
        chatDefaults: UserDefaults? = nil,
        tasks: [TaskRecord]? = nil,
        sendConfirmationTimeout: Duration = .seconds(10),
        terminalRuntimeRegistry: TerminalRuntimeRegistry = TerminalRuntimeRegistry()
    ) throws {
        let conversations = try LocalConversationFixture(
            pairsNativeDevice: pairsNativeDevice,
            inCoordinatorWorkspace: true,
            agent: agent,
            initialTranscript: try Self.userMessagesTranscript(initialUserMessages),
            tasks: tasks,
            sendConfirmationTimeout: sendConfirmationTimeout,
            terminalRuntimeRegistry: terminalRuntimeRegistry
        )
        self.conversations = conversations
        delivered = conversations.captureDeliveredText()
        let gate = StatusGateTyping()
        self.gate = gate
        // In a folder of its own, so a test can make it unwritable.
        queueFileURL = savesQueue
            ? URL(filePath: conversations.runtimeHome).appendingPathComponent("saved/coordinator-queue.json")
            : nil
        workspaceFileURL = savesWorkspaceRecord
            ? URL(filePath: conversations.runtimeHome).appendingPathComponent("saved/coordinator-workspace.json")
            : nil
        self.chatDefaults = chatDefaults
        launched = Self.makeController(
            conversations, gate: gate, queueFileURL: queueFileURL, workspaceFileURL: workspaceFileURL,
            clock: clock, defaults: chatDefaults
        )
        typedObserver = controller.typedEntries.sink { [weak self] entry in self?.typed.append(entry) }
        second = initialUserMessages.count + 5
        if agentReportsStart { reportAgentStart() }
        #expect(conversations.store.state.coordinator?.panelID == conversations.panelID)
    }

    /// The agent reported its session, as its start hook does.
    func reportAgentStart() {
        #expect(conversations.confirmCurrentLaunchBinding())
    }

    private static func coordinatorDirectory(_ conversations: LocalConversationFixture) -> URL {
        URL(filePath: conversations.runtimeHome).appendingPathComponent("coordinator")
    }

    private static func makeController(
        _ conversations: LocalConversationFixture,
        gate: StatusGateTyping,
        queueFileURL: URL?,
        workspaceFileURL: URL?,
        clock: Clock,
        defaults: UserDefaults?
    ) -> (CoordinatorController, CoordinatorChatModel) {
        let controller = CoordinatorController(
            store: conversations.store,
            sessionRuntimeStore: conversations.sessionRuntimeStore,
            launcher: nil,
            directoryURL: coordinatorDirectory(conversations),
            queueFileURL: queueFileURL,
            workspaceFileURL: workspaceFileURL,
            configLoader: { TasksConfig() },
            deliverText: { text, _ in
                gate.texts.append(text)
                return .delivered
            },
            promptState: { [weak registry = conversations.terminalRuntimeRegistry] panelID in
                registry?.promptState(panelID: panelID) ?? .unavailable
            },
            defaults: defaults,
            showTerminalFocus: TerminalFocusCoordinator(isApplicationActive: { clock.appIsActive })
        )
        controller.connectKeyboard(to: conversations.terminalRuntimeRegistry)
        controller.conversationAccess = conversations.service
        let chat = CoordinatorChatModel(
            controller: controller,
            access: conversations.service,
            defaults: defaults,
            now: { clock.now },
            isAppActive: { clock.appIsActive },
            activateApp: { clock.activations += 1 }
        )
        controller.chat = chat
        return (controller, chat)
    }

    /// Toastty quits, and its controller is gone when this returns. The
    /// controller lives until the `git` commands that it runs at launch end.
    /// After a `relaunch` without this, it can still type the messages that
    /// wait in its memory.
    func quit() async throws {
        chat.hide()
        typedObserver = nil
        let isGone: @MainActor () -> Bool = { [weak controller = controller] in controller == nil }
        launched = nil
        try await waitUntil("the end of the controller that quit", timeout: .seconds(60), isGone)
    }

    /// Toastty quit and launched again: a new controller over the same
    /// windows, the same agent conversation and the same saved queue. What
    /// the first controller held in memory is gone.
    func relaunch() {
        launched?.chat.hide()
        typedObserver = nil
        launched = Self.makeController(
            conversations, gate: gate, queueFileURL: queueFileURL, workspaceFileURL: workspaceFileURL,
            clock: clock, defaults: chatDefaults
        )
        typedObserver = controller.typedEntries.sink { [weak self] entry in self?.typed.append(entry) }
    }

    private let gate: StatusGateTyping

    @MainActor
    private final class StatusGateTyping {
        var texts: [String] = []
    }

    var store: AppStore { conversations.store }
    var panelID: UUID { conversations.panelID }

    /// Whether Toastty reads any conversation now. With Remote Access off,
    /// it does so only for an in-app subscriber.
    var isReadingConversations: Bool {
        conversations.terminalRuntimeRegistry.localInputObserver != nil
    }

    func tearDown() {
        launched?.chat.hide()
        conversations.removeRuntimeFiles()
    }

    // MARK: Transcript

    private static func line(_ payload: String, second: Int, type: String) -> Data {
        let timestamp = String(format: "2026-08-07T10:%02d:%02d.000Z", second / 60, second % 60)
        return Data((#"{"timestamp":"\#(timestamp)","type":"\#(type)","payload":\#(payload)}"# + "\n").utf8)
    }

    /// Builds saved history before a file reader can observe it.
    static func userMessagesTranscript(_ messages: [String]) throws -> Data {
        var data = Data()
        for (index, message) in messages.enumerated() {
            let escaped = String(decoding: try JSONEncoder().encode(message), as: UTF8.self)
            data.append(Self.line(
                #"{"type":"user_message","message":\#(escaped),"images":[],"local_images":[],"audio":[],"local_audio":[],"text_elements":[]}"#,
                second: index + 6, type: "event_msg"
            ))
        }
        return data
    }

    private var second = 5

    /// The transcript's next records are `seconds` later.
    func advanceTranscriptClock(seconds: Int) {
        second += seconds
    }

    private func append(_ payload: String, type: String = "event_msg") throws {
        second += 1
        try conversations.appendToTranscript(Self.line(payload, second: second, type: type))
    }

    /// The agent's message in the running turn, as Codex records it.
    func recordAgentMessage(_ text: String) throws {
        let escaped = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
        try append(
            #"{"type":"message","role":"assistant","content":[{"type":"output_text","text":\#(escaped)}]}"#,
            type: "response_item"
        )
    }

    /// The agent's transcript becomes another file with this message alone:
    /// Toastty reads it again from the start.
    func replaceTranscript(agentMessage text: String) throws {
        let escaped = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
        second += 1
        try Self.line(
            #"{"type":"message","role":"assistant","content":[{"type":"output_text","text":\#(escaped)}]}"#,
            second: second, type: "response_item"
        ).write(to: URL(filePath: conversations.resumeRecord.sessionFilePath), options: .atomic)
    }

    func report(_ kind: SessionStatusKind) {
        conversations.sessionRuntimeStore.updateStatus(
            sessionID: conversations.sessionID,
            status: SessionStatus(kind: kind, summary: kind.rawValue),
            at: Date()
        )
    }

    /// A message started turn `turn`: the agent reports that it works, and
    /// its transcript records the message.
    func startTurn(_ turn: Int, userText: String) throws {
        report(.working)
        try recordUserMessage(userText)
        try append(#"{"type":"task_started","turn_id":"turn-\#(turn)","started_at":1786000805,"model_context_window":258400,"collaboration_mode_kind":"default"}"#)
    }

    /// The transcript records a user message, as Codex records a steer
    /// that it took into the running turn.
    func recordUserMessage(_ userText: String) throws {
        let escaped = String(decoding: try JSONEncoder().encode(userText), as: UTF8.self)
        try append(#"{"type":"user_message","message":\#(escaped),"images":[],"local_images":[],"audio":[],"local_audio":[],"text_elements":[]}"#)
    }

    func endTurn(_ turn: Int) throws {
        report(.idle)
        try endTurnInTranscript(turn)
    }

    /// The transcript records the end of turn `turn`, and the agent's
    /// status does not change yet: Codex reports its status on a route of
    /// its own, which can come later.
    func endTurnInTranscript(_ turn: Int) throws {
        try append(#"{"type":"task_complete","turn_id":"turn-\#(turn)","last_agent_message":"Done.","started_at":1786000805,"completed_at":1786000821,"duration_ms":16000}"#)
    }

    func runTurn(_ turn: Int, userText: String) throws {
        try startTurn(turn, userText: userText)
        try endTurn(turn)
    }

    // MARK: Waiting

    func waitFor<Value>(
        _ description: String,
        timeout: Duration = .seconds(5),
        _ probe: @MainActor () -> Value?
    ) async throws -> Value {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if let value = probe() { return value }
            try await Task.sleep(for: .milliseconds(20))
        }
        if let value = probe() { return value }
        Issue.record("Timed out waiting for \(description)")
        throw LocalConversationFixtureError.timedOut
    }

    func waitUntil(
        _ description: String,
        timeout: Duration = .seconds(5),
        _ condition: @MainActor () -> Bool
    ) async throws {
        _ = try await waitFor(description, timeout: timeout) { condition() ? true : nil }
    }
}
