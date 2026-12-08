@testable import ConversationUI
import CoreState
import Foundation
import RemoteProtocol
import SwiftUI
import Testing
@testable import ToasttyApp
import XCTest

/// The coordinator's cards that wait, on the Mac: the list that the chat's
/// model reads from the whole conversation, and the rows that a user clicks
/// and drags.
///
/// Failure modes covered: a card that is gone from the list after a relaunch,
/// because the transcript loads only its newest page; a list that is empty
/// while Toastty reads a long conversation again; Show in chat for a card in
/// a page that is not loaded; a height that does not survive a relaunch, or
/// that the dock and the full view share; a paired device that reads a part of
/// the list, cards that wait for nothing, or an old list after the
/// conversation starts again.
@Suite(.serialized)
struct CoordinatorWaitingCardsTests {
    private static func cardMessage(_ name: String) -> String {
        """
        \(name) is ready.

        ```toastty-cards
        {"cards": [{"id": "\(name)", "task": "\(UUID().uuidString)", "kind": "review", "text": "Words."}]}
        ```
        """
    }

    @MainActor
    @Test func theListHoldsEveryCardOfTheConversationAlsoAfterARelaunch() async throws {
        let fixture = try CoordinatorChatFixture()
        defer { fixture.tearDown() }
        fixture.chat.show(panelID: fixture.panelID)
        try fixture.startTurn(1, userText: "What waits?")
        try fixture.recordAgentMessage(Self.cardMessage("one"))
        try fixture.recordAgentMessage(Self.cardMessage("two"))
        for index in 0 ..< CoordinatorChatModel.pageSize + 60 {
            try fixture.recordAgentMessage("Work \(index)")
        }
        try fixture.recordAgentMessage(Self.cardMessage("three"))
        try fixture.endTurn(1)
        func cardIDs() -> [String] { fixture.chat.cardMessages.flatMap(\.cards).map(\.id) }
        try await fixture.waitUntil("the cards as they arrive") { cardIDs() == ["one", "two", "three"] }

        fixture.chat.hide()
        fixture.controller.conversationAccess = nil
        try #require(!fixture.isReadingConversations)
        fixture.relaunch()
        let subscription = fixture.conversations.service.subscribeToConversation(inPanel: fixture.panelID)
        defer { subscription.cancel() }
        // While Toastty reads the file again, the list comes from the saved
        // page. It is never a part of the list.
        var lists: Set<[String]> = []
        let observer = fixture.chat.$cardMessages.sink { lists.insert($0.flatMap(\.cards).map(\.id)) }
        defer { observer.cancel() }
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the newest page after the relaunch") {
            subscription.isReadingInitialTranscript == false && fixture.chat.presentation.hasOlder
        }
        #expect(cardIDs() == ["one", "two", "three"])
        #expect(lists.subtracting([[]]) == [["one", "two", "three"]])

        // The first card is not in the loaded page: Show in chat loads it.
        let message = try #require(fixture.chat.cardMessages.first)
        #expect(fixture.chat.presentation.rows.contains { $0.id == message.rowID } == false)
        let show = try #require(fixture.chat.showInChat(message, cardID: "one"))
        show()
        #expect(fixture.chat.presentation.rows.contains { $0.id == message.rowID })
        #expect(fixture.chat.cardReveal == ToasttyCardReveal(id: 1, rowID: message.rowID, cardID: "one"))
        show()
        #expect(fixture.chat.cardReveal?.id == 2, "The same card can be shown again")
    }

    @MainActor
    @Test func theHeightIsSavedForTheDockAndTheFullViewApart() throws {
        let suiteName = "toastty.tests.coordinator-waiting-cards.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fixture = try CoordinatorChatFixture(chatDefaults: defaults)
        defer { fixture.tearDown() }
        #expect(fixture.chat.waitingCardsHeights.isEmpty)
        fixture.chat.setWaitingCardsHeight(95, host: .dock)
        fixture.chat.setWaitingCardsHeight(240, host: .panel)
        fixture.relaunch()
        #expect(fixture.chat.waitingCardsHeights == [.dock: 95, .panel: 240])
        // A double-click on the divider goes back to automatic.
        fixture.chat.setWaitingCardsHeight(nil, host: .dock)
        fixture.relaunch()
        #expect(fixture.chat.waitingCardsHeights == [.panel: 240])
    }

    /// A paired device reads the messages whose cards can still wait, with
    /// the revision that the coordinator's workspace names.
    @MainActor
    @Test func aPairedDeviceReadsTheMessagesWhoseCardsCanStillWait() async throws {
        func task(_ title: String) -> TaskRecord {
            TaskRecord(
                createdAt: Date(), text: title, title: title, slug: title.lowercased(), source: .cli,
                resolved: TaskFields(agent: "codex"), setup: .started
            )
        }
        let waits = task("Waits"), ends = task("Ends")
        func message(_ name: String, _ task: UUID, _ kind: String = "review") -> String {
            """
            \(name).

            ```toastty-cards
            {"cards": [{"id": "\(name)", "task": "\(task.uuidString)", "kind": "\(kind)", "text": "Words."}]}
            ```
            """
        }
        let fixture = try CoordinatorChatFixture(pairsNativeDevice: true, tasks: [waits, ends])
        defer { fixture.tearDown() }
        let conversations = fixture.conversations
        conversations.enableGateway()
        func named() -> String? {
            conversations.service.facadeSessionList(at: .now).workspaces.first(where: \.isCoordinator)?.coordinatorCardMessagesRevision
        }
        func names(_ messages: RemoteCoordinatorCardMessages?) -> [String] {
            (messages?.messages ?? []).map { String($0.text.prefix { $0 != "." }) }
        }
        func waitForMessages(_ expected: [String]) async throws -> RemoteCoordinatorCardMessages {
            try await fixture.waitFor("the messages \(expected)") {
                let messages = conversations.service.currentCoordinatorCardMessages()
                return names(messages) == expected ? messages : nil
            }
        }

        try fixture.startTurn(1, userText: "What waits?")
        try fixture.recordAgentMessage(message("one", waits.id))
        // A note asks nothing, and the Mac does not know the other task.
        try fixture.recordAgentMessage(message("note", waits.id, "note"))
        try fixture.recordAgentMessage(message("gone", UUID()))
        try fixture.recordAgentMessage("No cards.")
        try fixture.recordAgentMessage(message("two", ends.id, "stopped"))
        let first = try await waitForMessages(["one", "two"])
        #expect(named() == first.revision)

        // The device reads the same list, and a message is the event of its
        // sequence in the conversation that the device reads.
        let read = try conversations.gatewayCoordinatorCardMessages(credential: conversations.nativeCredential)
        #expect(read.status == 200)
        #expect(read.messages?.revision == first.revision)
        #expect(names(read.messages) == ["one", "two"])
        #expect(try conversations.gatewayCoordinatorCardMessages(credential: nil).status == 401)
        let events = try #require(conversations.service.coordinatorConversationEvents(first.conversationID))
        let event = try #require(events.first { $0.sequence == first.messages[1].sequence })
        #expect(event.timestamp == first.messages[1].timestamp)
        guard case .assistantMessage(let payload) = event.payload else {
            Issue.record("The sequence names another event")
            return
        }
        #expect(payload.text == first.messages[1].text)

        // A new card reaches the devices at once, also with the chat closed.
        let sent = conversations.server.broadcasts.count
        try fixture.recordAgentMessage(message("three", waits.id))
        let second = try await waitForMessages(["one", "two", "three"])
        #expect(second.revision != first.revision)
        try await fixture.waitUntil("a session list with the new revision") {
            conversations.server.broadcasts.dropFirst(sent).contains { message in
                guard case .sessionList(let snapshot) = message else { return false }
                return snapshot.workspaces.first(where: \.isCoordinator)?.coordinatorCardMessagesRevision == second.revision
            }
        }

        // A finished task's cards wait for nothing.
        try #require(conversations.taskBoard?.coordinator).records.save(id: ends.id) { $0.doneAt = Date() }
        let third = try await waitForMessages(["one", "three"])
        #expect(named() == third.revision)
        #expect(Set([first.revision, second.revision, third.revision]).count == 3)

        // The conversation starts again: other sequences, so another list.
        try fixture.replaceTranscript(agentMessage: message("again", waits.id))
        let again = try await waitForMessages(["again"])
        #expect(again.projectionGeneration > third.projectionGeneration)
        #expect(named() == again.revision)
    }

    /// Reply on a card ends its row once the reply is sent: while it waits for
    /// the coordinator's prompt, and after Toastty typed it. A Reply that the
    /// user cancels, or a reply that the user takes back, leaves the row. A
    /// paired device reads the same, and after a relaunch the row stays away.
    @MainActor
    @Test func aSentReplyEndsItsCardsRowOnTheMacAndOnADeviceAlsoAfterARelaunch() async throws {
        func task(_ title: String) -> TaskRecord {
            TaskRecord(
                createdAt: Date(), text: title, title: title, slug: title.lowercased(), source: .cli,
                resolved: TaskFields(agent: "codex"), setup: .started
            )
        }
        let first = task("First"), second = task("Second")
        func card(_ id: String, _ task: TaskRecord) -> String {
            #"{"id": "\#(id)", "task": "\#(task.id.uuidString)", "kind": "review", "text": "Words."}"#
        }
        let fixture = try CoordinatorChatFixture(pairsNativeDevice: true, tasks: [first, second])
        defer { fixture.tearDown() }
        fixture.conversations.enableGateway()
        fixture.conversations.service.installCoordinatorQueue(from: fixture.controller)
        fixture.chat.show(panelID: fixture.panelID)
        try fixture.startTurn(1, userText: "What waits?")
        try fixture.recordAgentMessage("One.\n\n```toastty-cards\n[\(card("one", first))]\n```")
        try fixture.recordAgentMessage("Two.\n\n```toastty-cards\n[\(card("a", first)), \(card("b", second))]\n```")
        try await fixture.waitUntil("the messages") { fixture.chat.cardMessages.count == 2 }
        try await fixture.waitUntil("the running turn") { fixture.chat.canStop }
        func replied() -> [Set<String>] { fixture.chat.cardMessages.map(\.repliedCardIDs) }
        func onTheDevice() -> [[String]] {
            fixture.conversations.service.currentCoordinatorCardMessages()?.messages.map { $0.repliedCardIDs ?? [] } ?? []
        }
        // Reply on the second card of the second message, as the card asks.
        let message = fixture.chat.cardMessages[1]
        let request = ToasttyMessageReplyRequest(
            rowID: message.rowID,
            text: CoordinatorMessageHeader.cardQuote(kind: .review, taskID: second.id, title: "Second", text: "Words."),
            timestamp: message.timestamp
        )

        fixture.chat.reply(to: request)
        fixture.chat.cancelReply()
        #expect(replied() == [[], []])

        fixture.chat.reply(to: request)
        fixture.chat.draft = "Wait for the second review."
        fixture.chat.send(queueing: true)
        try await fixture.waitUntil("the waiting reply on the Mac") { replied() == [[], ["b"]] }
        try await fixture.waitUntil("the waiting reply on a device") { onTheDevice() == [[], ["b"]] }

        let entry = try #require(fixture.controller.queuedEntries.first)
        fixture.chat.perform(.edit(clientRequestID: entry.id, text: ""))
        try await fixture.waitUntil("the reply taken back on the Mac") { replied() == [[], []] }
        try await fixture.waitUntil("the reply taken back on a device") { onTheDevice() == [[], []] }

        fixture.chat.send(queueing: true)
        try fixture.endTurn(1)
        let typed = try await fixture.waitFor("the typed reply") { fixture.delivered.texts.first }
        #expect(typed.contains("> Review card for [Second](toastty://task/\(second.id.uuidString)): Words."))
        try fixture.startTurn(2, userText: typed)
        try fixture.endTurn(2)
        try await fixture.waitUntil("the reply in the conversation") {
            fixture.controller.queuedEntries.isEmpty && replied() == [[], ["b"]]
        }
        try await fixture.waitUntil("the reply in the conversation on a device") { onTheDevice() == [[], ["b"]] }

        // As a quit: nothing reads the conversation, also not for a device.
        fixture.conversations.service.setEnabled(false, persist: false)
        fixture.chat.hide()
        fixture.controller.conversationAccess = nil
        try await fixture.waitUntil("no reader of the conversation") { !fixture.isReadingConversations }
        fixture.relaunch()
        let subscription = fixture.conversations.service.subscribeToConversation(inPanel: fixture.panelID)
        defer { subscription.cancel() }
        // The saved page and the file read again both hold the reply: the row
        // never comes back.
        var lists: Set<[Set<String>]> = []
        let observer = fixture.chat.$cardMessages.sink { lists.insert($0.map(\.repliedCardIDs)) }
        defer { observer.cancel() }
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the newest page after the relaunch") {
            subscription.isReadingInitialTranscript == false && fixture.chat.cardMessages.count == 2
        }
        #expect(replied() == [[], ["b"]])
        #expect(lists.subtracting([[]]) == [[[], ["b"]]])
    }

    /// A direct session reports its messages itself. They reach the devices
    /// as a terminal agent's do.
    @MainActor
    @Test func aDirectSessionsCardsReachAPairedDevice() async throws {
        let task = TaskRecord(
            createdAt: Date(), text: "Waits", title: "Waits", slug: "waits", source: .cli,
            resolved: TaskFields(agent: "claude"), setup: .started
        )
        let fixture = try CoordinatorChatFixture(pairsNativeDevice: true, agent: .claude, tasks: [task])
        defer { fixture.tearDown() }
        let conversations = fixture.conversations
        conversations.enableGateway()
        conversations.sessionRuntimeStore.markDirectSession(sessionID: conversations.sessionID)
        let session = DirectSessionStandIn(
            panelID: fixture.panelID, sessionID: conversations.sessionID, service: conversations.service
        )
        conversations.service.attachDirectSession(session)
        try await fixture.waitUntil("an empty list") { conversations.service.currentCoordinatorCardMessages()?.messages.isEmpty == true }

        let text = "One.\n\n```toastty-cards\n[{\"id\": \"one\", \"task\": \"\(task.id.uuidString)\", \"kind\": \"review\"}]\n```"
        let content = try #require(String(data: JSONEncoder().encode(text), encoding: .utf8))
        session.agentWrites(#"{"type":"assistant","uuid":"a1","message":{"id":"api-1","model":"claude-haiku","stop_reason":"end_turn","content":[{"type":"text","text":\#(content)}]}}"#)
        let messages = try await fixture.waitFor("the direct session's card") {
            conversations.service.currentCoordinatorCardMessages().flatMap { $0.messages.isEmpty ? nil : $0 }
        }
        #expect(messages.messages.map(\.text) == [text])
        #expect(try conversations.gatewayCoordinatorCardMessages(credential: conversations.nativeCredential).messages?.revision == messages.revision)
    }
}

extension LocalConversationFixture {
    /// Reads the coordinator's messages with cards through the gateway's own
    /// request handler, as a device would.
    func gatewayCoordinatorCardMessages(
        credential: String?
    ) throws -> (status: Int, messages: RemoteCoordinatorCardMessages?) {
        var headers = ["tailscale-user-login": "owner@example.com"]
        if let credential { headers["authorization"] = "Bearer \(credential)" }
        let http = RemoteGatewayHTTPRequest(
            method: "GET", path: RemoteCoordinatorCardMessagesPolicy.path, headers: headers, body: Data()
        )
        guard case .respond(let response) = gatewayHandler.handle(http, at: .now) else {
            throw LocalConversationFixtureError.unexpectedGatewayOutcome
        }
        return (
            response.status,
            try? ConversationEventCoding.makeDecoder().decode(RemoteCoordinatorCardMessages.self, from: response.body)
        )
    }
}

extension CoordinatorChatViewTests {
    private static let waitingChatSize = CGSize(width: 360, height: 618)

    /// The dock's chat as the approved page draws it: 8 cards that wait, and
    /// the messages above them.
    @available(macOS 15.0, *)
    private struct WaitingCardsChat: View {
        let state: ToasttyWaitingCardRowsState
        let saved: SavedHeight
        let messages: [ToasttyCardMessage]
        let cards: ToasttyMessageCards
        let transcript: ToasttyConversationPresentationState
        @State private var selections = ToasttyOfferSelections()

        var body: some View {
            GeometryReader { geometry in
                VStack(spacing: 0) {
                    ToasttyTranscriptView(
                        state: transcript, isSubmitting: false, jumpToLiveEdgeRequest: .constant(0), canAcknowledgeRead: false,
                        options: CoordinatorChatView.transcriptOptions, replyToMessage: { _ in }
                    )
                    ToasttyWaitingCardRowsView(
                        state: state, messages: messages, requests: [], requestEnding: { _ in nil }, chatHeight: geometry.size.height, savedHeight: saved.height,
                        saveHeight: { saved.height = $0 }, maximumContentWidth: 760, showsQuestions: false,
                        reply: { _ in }, showInChat: { _, _ in {} }, requestCard: { _ in EmptyView() }
                    )
                }
            }
            .toasttyMessageCards(cards)
            .environment(selections)
        }
    }

    @Observable @MainActor
    final class SavedHeight {
        var height: CGFloat?
    }

    @MainActor
    private final class RunCounter {
        var count = 0
    }

    /// A user opens and closes cards with the arrow at the end of a row: the
    /// same point opens the card and closes it, for each row, also when the
    /// rows are scrolled. So a second click never reaches a card's button.
    /// The divider makes the rows higher and one line high, and a
    /// double-click goes back to automatic.
    func testTheArrowOpensAndClosesACardInTheSamePlaceAndTheDividerResizes() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let size = Self.waitingChatSize
        let runs = RunCounter()
        let fixture = try WaitingCardsFixture(run: { runs.count += 1 })
        let state = ToasttyWaitingCardRowsState()
        let saved = SavedHeight()
        func chat(_ count: Int) -> AnyView {
            AnyView(
                WaitingCardsChat(
                    state: state, saved: saved, messages: Array(fixture.messages.prefix(count)), cards: fixture.cards,
                    transcript: fixture.transcript
                )
                .environment(\.conversationLinkPresenter, fixture.chips)
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, .dark)
            )
        }
        let hostingView = NSHostingView(rootView: chat(0))
        let window = PointerWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.acceptsMouseMovedEvents = true
        window.contentView = hostingView
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func show(_ count: Int, name: String) throws {
            hostingView.rootView = chat(count)
            Self.pump(0.6)
            hostingView.layoutSubtreeIfNeeded()
            try attachImage(of: hostingView, name: name)
        }
        for count in [0, 1, 3, 8] {
            try show(count, name: "waiting-cards-dock-\(count)")
            XCTAssertEqual(state.rows.count, count)
        }

        func click(_ point: CGPoint) throws {
            try Self.send(.leftMouseDown, at: point, in: hostingView)
            Self.pump(0.05)
            try Self.send(.leftMouseUp, at: point, in: hostingView)
            Self.pump(0.35)
        }
        /// The arrow of the row that is `place` rows above the lowest one.
        func arrow(_ place: Int) -> CGPoint {
            CGPoint(x: size.width - 19, y: size.height - 15 - CGFloat(place) * 31)
        }
        func clickTwice(_ place: Int, expecting row: ToasttyWaitingCardRow) throws {
            let before = runs.count
            try click(arrow(place))
            XCTAssertEqual(state.openID, row.id, "The arrow opens \(row.title)")
            try attachImage(of: hostingView, name: "waiting-cards-dock-open-\(row.identifier)")
            try click(arrow(place))
            XCTAssertNil(state.openID, "The same point closes \(row.title)")
            XCTAssertEqual(runs.count, before, "No click reached a card's button")
        }
        for place in 0 ..< 6 {
            try clickTwice(place, expecting: state.rows[7 - place])
        }

        // Scrolled to the newest two cards, the rows keep their places too.
        let scrollView = try XCTUnwrap(Self.scrollViews(in: hostingView).last { $0.frame.height < 190 })
        let document = try XCTUnwrap(scrollView.documentView)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? 0 : document.frame.height - scrollView.contentView.bounds.height))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        Self.pump(0.4)
        try attachImage(of: hostingView, name: "waiting-cards-dock-scrolled")
        for place in 0 ..< 5 {
            try clickTwice(place, expecting: state.rows[5 - place])
        }

        // The divider: up for more rows, down to one line.
        func drag(from start: CGFloat, to end: CGFloat) throws {
            try Self.send(.leftMouseDown, at: CGPoint(x: 120, y: start), in: hostingView)
            for step in 1 ... 6 {
                try Self.send(.leftMouseDragged, at: CGPoint(x: 120, y: start + (end - start) * CGFloat(step) / 6), in: hostingView)
                Self.pump(0.03)
            }
            try Self.send(.leftMouseUp, at: CGPoint(x: 120, y: end), in: hostingView)
            Self.pump(0.4)
        }
        let divider = size.height - 186 - 6
        try drag(from: divider, to: divider - 80)
        XCTAssertEqual(try XCTUnwrap(saved.height), 266, accuracy: 3)
        try attachImage(of: hostingView, name: "waiting-cards-dock-dragged-up")
        let dragged = CGPoint(x: 120, y: size.height - 247 - 6)
        for clickCount in 1 ... 2 {
            try Self.send(.leftMouseDown, at: dragged, in: hostingView, clickCount: clickCount)
            try Self.send(.leftMouseUp, at: dragged, in: hostingView, clickCount: clickCount)
        }
        Self.pump(0.4)
        XCTAssertNil(saved.height, "A double-click goes back to automatic")
        // Fewer rows: those nearest to the message field stay in view.
        try drag(from: divider, to: size.height - 62 - 6)
        XCTAssertEqual(try XCTUnwrap(saved.height), 62, accuracy: 3)
        try attachImage(of: hostingView, name: "waiting-cards-dock-two-rows")
        try clickTwice(0, expecting: state.rows[7])
        try clickTwice(1, expecting: state.rows[6])
        try drag(from: size.height - 62 - 6, to: size.height - 10)
        XCTAssertEqual(try XCTUnwrap(saved.height), 30, accuracy: 1)
        try attachImage(of: hostingView, name: "waiting-cards-dock-one-line")
        // A click on the line shows the rows again.
        try click(CGPoint(x: 60, y: size.height - 15))
        XCTAssertNil(saved.height)
        XCTAssertNil(state.openID)
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        view.subviews.flatMap { subview in
            ((subview as? NSScrollView).map { [$0] } ?? []) + scrollViews(in: subview)
        }
    }

    /// The cards and messages of the approved page.
    @MainActor
    private struct WaitingCardsFixture {
        var messages: [ToasttyCardMessage] = []
        var cards: ToasttyMessageCards
        var transcript: ToasttyConversationPresentationState
        var chips: ConversationLinkPresenter

        init(run: @escaping @MainActor () -> Void) throws {
            let runID = RemoteProjectionRunID()
            let conversationID = RemoteConversationID()
            let alerts = UUID(), live = UUID(), name = UUID()
            func review(_ title: String, _ pullRequest: Int?, report: Bool = true) -> RemoteTaskSummary {
                let merge = RemoteTaskActionItem(action: .merge, title: "Merge PR #\(pullRequest ?? 0)")
                let complete = RemoteTaskActionItem(action: .markDone, title: "Complete Task")
                return RemoteTaskSummary(
                    id: UUID(), title: title, group: .needsYou, mark: .review, statusLine: "", stageTitle: "", stageReason: "",
                    taskSpaceWorkspaceID: UUID(),
                    pullRequest: pullRequest.map {
                        RemoteTaskPullRequest(number: $0, url: URL(string: "https://github.com/example/toastty/pull/\($0)")!, state: .open, checks: .passing)
                    },
                    activityAt: Date(timeIntervalSince1970: 0),
                    mergeControl: pullRequest == nil
                        ? RemoteTaskMergeControl(kind: .completeTask, title: complete.title, action: complete)
                        : RemoteTaskMergeControl(kind: .merge, title: merge.title, action: merge),
                    scratchpads: report ? [RemoteTaskScratchpad(documentID: UUID(), title: "Verification report")] : []
                )
            }
            func question(_ title: String, _ request: UUID, _ text: String) -> RemoteTaskSummary {
                RemoteTaskSummary(
                    id: UUID(), title: title, group: .needsYou, mark: .question, statusLine: "", stageTitle: "", stageReason: "",
                    taskSpaceWorkspaceID: UUID(), activityAt: Date(timeIntervalSince1970: 0),
                    question: RemoteTaskQuestion(id: request, text: text)
                )
            }
            let tasks = [
                review("Toastty saved-state lock", 611),
                question("iPhone alerts for repeated failures", alerts, "Should a second failure send a second alert?"),
                RemoteTaskSummary(
                    id: UUID(), title: "Website screenshots for 0.6", group: .needsYou, statusLine: "", stageTitle: "", stageReason: "",
                    activityAt: Date(timeIntervalSince1970: 0), actions: [RemoteTaskActionItem(action: .retry, title: "Retry Setup")],
                    attention: .setupFailed
                ),
                question("Shared pages on the phone", name, "Should Home call the pages that other people shared with you “Shared with me”?"),
                review("Sender messages as one quiet line", 629),
                review("Background jobs, part 2", 471),
                review("Cause of the sign-in retry", nil),
                question("Live check of the saved-state lock", live, "Restart the live check on the Mac mini?"),
            ]
            let texts = [
                #"- **Cause:** two copies of Toastty could open the same saved state and overwrite each other.\n- **Fix:** the second copy quits at once, and an alert names the running copy.\n- **Changes:** the launch path and one alert.\n- **For you:** merge."#,
                #"- **Proof:** a mockup of each answer is in its Scratchpad.\n- **For you:** pick A: a slower failure already does this."#,
                #"- **Cause:** the package download timed out while Toastty made the worktree.\n- **For you:** retry; the download works again."#,
                #"- **For you:** pick Yes; it is the name that the Mac uses."#,
                #"- **Changes:** a message from a task shows as one line that opens in place.\n- **For you:** merge if the centered line looks right to you."#,
                #"- **Changes:** a job works on a copy, and nothing is live until you publish.\n- **For you:** merge PR #468 first, then this one."#,
                #"- **Cause:** the sign-in came back without its cookie, so the server refused it.\n- **For you:** complete the task, or reply “log it” for a log line."#,
                #"- **For you:** pick Yes; the check now stops after 15 minutes at most."#,
            ]
            let more = [
                "", #", "request": "\#(alerts.uuidString)", "choices": ["A: Send a second alert", "B: Replace the old alert", "C: Stay silent"], "suggested": "A: Send a second alert""#,
                "", #", "request": "\#(name.uuidString)", "choices": ["Yes", "No"], "suggested": "Yes""#, "", "", "",
                #", "request": "\#(live.uuidString)", "choices": ["Yes", "No"], "suggested": "Yes""#,
            ]
            func event(_ sequence: UInt64, _ text: String) -> ConversationEvent {
                ConversationEvent(
                    conversationID: conversationID, sequence: sequence, eventID: "event-\(sequence)",
                    timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(sequence)), provider: .claude,
                    payload: .assistantMessage(ConversationAssistantMessagePayload(text: text, phase: .final))
                )
            }
            for (index, task) in tasks.enumerated() {
                let kind = task.attention == .setupFailed ? "stopped" : task.question == nil ? "review" : "question"
                let text = """
                    [\(task.title)](toastty://task/\(task.id.uuidString)) waits for you.

                    ```toastty-cards
                    {"cards": [{"id": "card-\(index + 1)", "task": "\(task.id.uuidString)", "kind": "\(kind)", "text": "\(texts[index])"\(more[index])}]}
                    ```
                    """
                messages.append(try XCTUnwrap(ToasttyCardMessage(
                    event: event(UInt64(index + 1), text), projectionRunID: runID, projectionGeneration: 1
                )))
            }
            cards = ToasttyMessageCards(
                tasks: Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) }), canActOnTasks: true,
                actions: ToasttyMessageCardActions(
                    run: { _, _, _ in run() }, answer: { _ in run(); return nil }, openScratchpad: { _, _ in run() }
                )
            )
            let candidate = UUID()
            chips = .taskChips([
                candidate: ConversationLinkChip(
                    markColor: ConversationChipColor(red: 124 / 255, green: 196 / 255, blue: 127 / 255), title: "Candidate check on the Mac mini"
                ),
            ].merging(tasks.map { task in
                let color = task.attention == .setupFailed ? ToasttyMessageCardTone.stopped : task.question == nil ? .review : .question
                return (task.id, ConversationLinkChip(
                    markColor: ConversationChipColor(red: color.red, green: color.green, blue: color.blue), title: task.title
                ))
            }, uniquingKeysWith: { first, _ in first }))
            let said = [
                "0.6 needs two more pull requests. Both run their checks now, and I tell you when the release can start.",
                "[Candidate check on the Mac mini](toastty://task/\(candidate.uuidString)) passed all 9 checks. Nothing needs you for it.",
                "The nightly build passed. It is 4 minutes faster than yesterday, because the package cache works again.",
            ]
            let rows = said.enumerated().map { index, text in
                ToasttyTranscriptRow(
                    id: ToasttyTranscriptRowID(
                        projectionRunID: runID.rawValue, projectionGeneration: 1, conversationID: conversationID.rawValue,
                        sequence: UInt64(100 + index)
                    ),
                    timestamp: Date(timeIntervalSince1970: 1_800_000_100 + Double(index)), provider: .claude,
                    content: .assistantMessage(text: text, phase: .final), eventID: "said-\(index)"
                )
            }
            transcript = ToasttyConversationPresentationState(rows: rows, phase: .live, revision: .initial, historyTruncated: false)
        }
    }
}
