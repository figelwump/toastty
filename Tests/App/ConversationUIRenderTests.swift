import AppKit
@testable import ConversationUI
import RemoteProtocol
import SwiftUI
import XCTest

/// Hosts the conversation transcript that the iPhone app also uses in an
/// AppKit window, and keeps the image on the test result for visual review.
@MainActor
final class ConversationUIRenderTests: XCTestCase {
    private static let transcriptSize = CGSize(width: 560, height: 1_700)

    func testFixtureConversationRendersWithSharedViews() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let transcript = ToasttyTranscriptView(
            state: Self.fixtureState,
            isSubmitting: false,
            interactionAnswerStates: [Self.question.id: Self.questionAnswerState],
            readAcknowledgementEpoch: .working,
            workingIndicator: ToasttyTranscriptWorkingIndicator(turnElapsed: .init(
                secondsAtReceipt: 75,
                receivedAtMonotonicTime: ProcessInfo.processInfo.systemUptime
            )),
            jumpToLiveEdgeRequest: .constant(0),
            canAcknowledgeRead: false
        )
        let (hostingView, window) = Self.host(transcript, size: Self.transcriptSize)
        defer { window.close() }

        // The AppKit text views carry the selectable message text.
        let textViews = Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self)
        func textView(containing fragment: String) throws -> ToasttyTranscriptTextView {
            try XCTUnwrap(
                textViews.first { $0.string.contains(fragment) },
                "No rendered text view contains \"\(fragment)\""
            )
        }
        let userMessage = try textView(containing: "Share the conversation renderer")
        let paragraph = try textView(containing: "both Tuist graphs")
        let codeBlock = try textView(containing: "tuist generate --no-open")
        let tableCell = try textView(containing: "NSTextView")
        for view in [userMessage, paragraph, codeBlock, tableCell] {
            XCTAssertGreaterThan(view.frame.width, 0)
            XCTAssertGreaterThan(view.frame.height, 0)
            XCTAssertLessThanOrEqual(view.frame.width, Self.transcriptSize.width)
        }
        // A long paragraph wraps inside the transcript width; a short bubble
        // keeps its own width.
        let lineHeight = try XCTUnwrap(userMessage.layoutManager).defaultLineHeight(
            for: try XCTUnwrap(userMessage.font)
        )
        XCTAssertGreaterThan(paragraph.frame.height, lineHeight * 2)
        XCTAssertLessThan(userMessage.frame.width, paragraph.frame.width)

        let bitmap = try Self.snapshot(hostingView)
        XCTAssertGreaterThan(
            Self.sampledColorCount(in: bitmap), 12,
            "The transcript must draw more than its background"
        )
        try keep(bitmap, name: "conversation-ui-macos-fixture")
    }

    /// A message keeps its bubble size and place from sending to sent, so
    /// the bubble does not grow and shrink back, or move, when the message
    /// arrives. On the Mac the sent row has no caption; on the iPhone it
    /// says how it was sent. Where messages have a copy button, the sending
    /// bubble keeps the button's space. A reply's quote line is the same in
    /// both, also when the sent row's quote opens the message it quotes.
    /// Earlier messages fill the view, so
    /// the transcript stays at its bottom edge, as in a real conversation.
    func testSendingBubbleKeepsTheSizeOfTheSentBubble() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let text = "Merge it."
        let earlier = (1...4).map { index in
            Self.row(UInt64(index), .assistantMessage(
                text: "Earlier answer \(index), long enough to take a few lines in the narrow test window.",
                phase: .final
            ))
        }
        let cases: [(name: String, caption: String?, origin: ConversationMessageOrigin, copyButton: Bool, replies: Bool)] = [
            ("mac", nil, .local, false, false),
            ("iphone", "sent remotely", .remote, false, false),
            ("mac-copy-button", nil, .local, true, false),
            ("mac-reply", nil, .local, true, true),
        ]
        for (name, caption, origin, copyButton, replies) in cases {
            let options = ToasttyTranscriptOptions(showsMessageCopyButton: copyButton)
            let quoted = "Earlier answer 4, long enough to take a few lines in the narrow test window."
            let sendingQuote = replies ? ToasttyMessageQuote(text: quoted, timeText: "14:05") : nil
            let sentQuote = replies ? ToasttyMessageQuote(text: quoted, timeText: "14:05", sourceRowID: earlier[3].id) : nil
            let sending = try bubbleHeight(of: text, named: "sending-bubble-\(name)", options: options, replies: replies, in: .init(
                rows: earlier,
                sendItems: [ToasttySendPresentationItem(
                    clientRequestID: "sending", text: text,
                    content: .optimistic(response: .accepted), sentCaption: caption, quote: sendingQuote
                )],
                phase: .live, revision: .initial, historyTruncated: false
            ))
            let sent = try bubbleHeight(of: text, named: "sent-bubble-\(name)", options: options, replies: replies, in: .init(
                rows: earlier + [Self.row(5, .userMessage(text: text, origin: origin, quote: sentQuote))],
                sendItems: [], phase: .live, revision: .initial, historyTruncated: false
            ))
            XCTAssertEqual(sending.height, sent.height, "\(name): the sending bubble must match the sent bubble's height")
            XCTAssertEqual(sending.top, sent.top, "\(name): the bubble must not move when the message is sent")
        }
    }

    /// The height in points of the bubble that holds `text`, and its top
    /// edge, measured from the drawn pixels in a column inside the bubble's
    /// leading padding.
    @available(macOS 15.0, *)
    private func bubbleHeight(
        of text: String,
        named name: String,
        options: ToasttyTranscriptOptions,
        replies: Bool = false,
        in state: ToasttyConversationPresentationState
    ) throws -> (height: CGFloat, top: CGFloat) {
        let size = CGSize(width: 480, height: 220)
        let transcript = ToasttyTranscriptView(
            state: state,
            isSubmitting: false,
            interactionAnswerStates: [:],
            readAcknowledgementEpoch: .working,
            workingIndicator: nil,
            jumpToLiveEdgeRequest: .constant(0),
            canAcknowledgeRead: false,
            options: options,
            replyToMessage: replies ? { @MainActor _ in } : nil
        )
        let (hostingView, window) = Self.host(transcript, size: size)
        defer { window.close() }
        let textView = try XCTUnwrap(
            Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self)
                .first { $0.string.contains(text) },
            "No rendered text view contains \"\(text)\""
        )
        let textRect = textView.convert(textView.bounds, to: hostingView)
        let bitmap = try Self.snapshot(hostingView)
        try keep(bitmap, name: name)

        let scale = CGFloat(bitmap.pixelsWide) / hostingView.bounds.width
        let x = Int((textRect.minX - 6) * scale)
        // The transcript's left edge is plain background on every row.
        func isBubble(_ y: Int) -> Bool {
            guard y >= 0, y < bitmap.pixelsHigh,
                  let pixel = bitmap.colorAt(x: x, y: y),
                  let background = bitmap.colorAt(x: 2, y: y) else { return false }
            return abs(pixel.redComponent - background.redComponent)
                + abs(pixel.greenComponent - background.greenComponent)
                + abs(pixel.blueComponent - background.blueComponent) > 0.03
        }
        var top = Int(textRect.midY * scale)
        XCTAssertTrue(isBubble(top), "\(name): the measured column must start inside the bubble")
        while isBubble(top - 1) { top -= 1 }
        var bottom = Int(textRect.midY * scale)
        while isBubble(bottom + 1) { bottom += 1 }
        return (CGFloat(bottom - top + 1) / scale, CGFloat(top) / scale)
    }

    /// A task the user mentioned shows in the user's own message as the
    /// chip the coordinator's text gets. The rest of the message, a web
    /// link and Markdown included, shows as typed; so does a link to a task
    /// the host does not know.
    func testAMentionedTaskShowsAsAChipInTheUsersMessage() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let known = "8C2F1D3A-4B5C-4D6E-8F70-1A2B3C4D5E6F"
        let unknown = "41B7E9C0-1111-4222-8333-444455556666"
        let chip = ConversationLinkChip(
            markColor: ConversationChipColor(red: 0.56, green: 0.36, blue: 0.85),
            title: "Fix the unread dot",
            detail: "#312"
        )
        let presenter = ConversationLinkPresenter(revision: 1) { url in
            guard url.scheme == "toastty" else { return nil }
            return url.absoluteString.hasSuffix(known) ? .chip(chip) : .plainText
        }
        let rows = [
            Self.row(1, .userMessage(
                text: "is [Fix the unread dot](toastty://task/\(known)) blocked on "
                    + "[Gone](toastty://task/\(unknown))? See [docs](https://example.com), *as typed*.",
                origin: .local
            )),
            Self.row(2, .assistantMessage(
                text: "Yes: [Fix the unread dot](toastty://task/\(known)) waits for your answer.",
                phase: .final
            )),
        ]
        let state = ToasttyConversationPresentationState(rows: rows, phase: .live, revision: .initial, historyTruncated: false)
        let transcript = ToasttyTranscriptView(
            state: state,
            isSubmitting: false,
            readAcknowledgementEpoch: nil,
            jumpToLiveEdgeRequest: .constant(0),
            canAcknowledgeRead: false
        )
        .environment(\.conversationLinkPresenter, presenter)
        let (hostingView, window) = Self.host(transcript, size: CGSize(width: 560, height: 360))
        defer { window.close() }

        let textViews = Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self)
        let user = try XCTUnwrap(textViews.first { $0.string.hasPrefix("is ") })
        XCTAssertTrue(user.string.contains("Fix\u{00A0}the\u{00A0}unread\u{00A0}dot"), user.string)
        XCTAssertFalse(user.string.contains("toastty://task/\(known)"), user.string)
        XCTAssertTrue(
            user.string.contains("blocked on [Gone](toastty://task/\(unknown))? See [docs](https://example.com), *as typed*."),
            user.string
        )
        try keep(Self.snapshot(hostingView), name: "conversation-ui-macos-user-mention-chip")
    }

    // MARK: - Offers

    /// The offers of a daily list, as the coordinator writes them.
    static let offersMessage = """
    5 items block work, and 1 task closes by default. 7 offers are below.

    ```toastty-offers
    {"offers": [
      {"id": "plain-send-task", "kind": "task", "title": "Plain `task send` leaves an occupied prompt untouched",
       "what": "A plain `toastty task send` returns \\"try again\\" when the agent's prompt holds text.",
       "example": "You type half a message in a task's terminal, and another agent sends that task a message. Today the two texts can mix.",
       "why": "The third security finding before 0.10.0. You deferred it.",
       "yes": "A task in toastty from `main`: claude, claude-opus-5-5, xhigh.", "suggested": "yes", "list": 2, "lists": 3},
      {"id": "release-hold-rule", "kind": "rule", "title": "Releases: hold merges into the default branch while a release task is open",
       "what": "While a release task of a repository is open, hold merges into that repository's default branch.",
       "example": "A change merges while the release builds, and the published build no longer matches the checked commit.",
       "yes": "This line under Releases in `policy.md`.", "suggested": "yes", "list": 2, "lists": 3},
      {"id": "disk-fix-task", "kind": "task", "title": "Test runs on the Mac mini delete their compiler caches",
       "example": "On 2026-11-20 the Mac mini had 0.7 GiB free.", "suggested": "yes", "list": 3, "lists": 3},
      {"id": "toastty-dev-check-task", "kind": "task", "title": "Check that toastty.dev offers 0.10.0", "suggested": "yes", "list": 1, "lists": 3},
      {"id": "signed-build-check", "kind": "task", "title": "One check of the signed build before a release", "suggested": "yes"},
      {"id": "busy-agent-message", "kind": "task", "title": "Deliver a message to a busy agent when its turn ends", "suggested": "yes"},
      {"id": "preamble-chat-task", "kind": "task", "title": "The first-run preamble shows sooner", "suggested": "skip", "list": 3, "lists": 3},
      {"id": "model-list-task", "kind": "task", "title": "A command that lists each agent's model IDs", "suggested": "skip", "list": 2, "lists": 3}
    ]}
    ```
    """

    /// The coordinator's offers draw as cards in a chat that answers
    /// offers, and as the block's text in any other chat. The image is the
    /// cards' evidence; the chat's live check clicks them.
    func testTheCoordinatorsOffersDrawAsCards() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let rows = [
            Self.row(1, .userMessage(text: "What waits for me?", origin: .local)),
            Self.row(2, .assistantMessage(text: Self.offersMessage, phase: .final)),
        ]
        let state = ToasttyConversationPresentationState(rows: rows, phase: .live, revision: .initial, historyTruncated: false)
        func transcript(offers: ToasttyOfferCards?) -> some View {
            ToasttyTranscriptView(
                state: state,
                isSubmitting: false,
                readAcknowledgementEpoch: nil,
                jumpToLiveEdgeRequest: .constant(0),
                canAcknowledgeRead: false,
                options: Self.coordinatorOptions,
                offers: offers
            )
        }
        let size = CGSize(width: 620, height: 760)
        func shownTexts(_ hostingView: NSView) -> String {
            Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self).map(\.string).joined(separator: "\n")
        }

        // A chat that answers no offers shows the block as it is written.
        let (plainView, plainWindow) = Self.host(transcript(offers: nil), size: size)
        XCTAssertTrue(shownTexts(plainView).contains("\"id\": \"plain-send-task\""))
        plainWindow.close()

        // The user answered one offer before.
        let answers = ToasttyOfferAnswers().adding(waitingMessages: [CoordinatorMessageHeader.answersMessage(
            [CoordinatorOfferAnswer(offerID: "disk-fix-task", title: "Test runs on the Mac mini", choice: .yes)], time: nil
        )])
        let cards = ToasttyOfferCards(answers: answers, actions: ToasttyOfferActions(send: { _, _ in true }, ask: { _, _ in }))
        let (hostingView, window) = Self.host(transcript(offers: cards), size: size)
        defer { window.close() }
        let shown = shownTexts(hostingView)
        XCTAssertTrue(shown.contains("5 items block work"), shown)
        XCTAssertFalse(shown.contains("plain-send-task"), "The cards replace the block's text: \(shown)")
        try keep(Self.snapshot(hostingView), name: "conversation-ui-macos-offer-cards")

        // The same group with a card open, two choices made and the folded
        // lines open.
        let group = try XCTUnwrap(ToasttyMarkdownParser.parse(Self.offersMessage).compactMap { block -> CoordinatorOfferGroup? in
            if case .offers(let group) = block.style { return group }
            return nil
        }.first)
        let offerRow = ToasttyOfferRow(rowID: rows[1].id, timestamp: rows[1].timestamp)
        let selections = ToasttyOfferSelections()
        selections.openOffers = [.init(rowID: offerRow.rowID, offerID: "plain-send-task")]
        selections.choose(.yes, for: .init(rowID: offerRow.rowID, offerID: "plain-send-task"))
        selections.groupsShowingMore = [offerRow.rowID]
        selections.toggleSkipAll(ToasttyOfferGroupLayout(group).skips, in: offerRow, answers: answers)
        let openSize = CGSize(width: 620, height: 640)
        let (openView, openWindow) = Self.host(
            ToasttyOfferGroupView(group: group)
                .environment(\.toasttyOfferCards, cards)
                .environment(\.toasttyDrawsOfferCards, true)
                .environment(\.toasttyOfferRow, offerRow)
                .environment(selections)
                .padding(16)
                .frame(maxHeight: .infinity, alignment: .top)
                .background(ConversationDesignTokens.background),
            size: openSize
        )
        defer { openWindow.close() }
        // The open card's details are the coordinator's text.
        XCTAssertTrue(shownTexts(openView).contains("returns \"try again\" when the agent's prompt holds text"))
        XCTAssertEqual(selections.pendingAnswers(for: group, in: offerRow, answers: answers).map(\.offerID),
                       ["plain-send-task", "preamble-chat-task", "model-list-task"])
        try keep(Self.snapshot(openView), name: "conversation-ui-macos-offer-cards-open")
    }

    // MARK: - Review cards

    private static let reviewTaskID = UUID(uuidString: "6A1C0A52-1F0E-4C55-9C3B-4B7E4B0D1A01")!
    private static let blockedTaskID = UUID(uuidString: "6A1C0A52-1F0E-4C55-9C3B-4B7E4B0D1A02")!
    private static let mergedTaskID = UUID(uuidString: "6A1C0A52-1F0E-4C55-9C3B-4B7E4B0D1A03")!
    private static let unknownTaskID = UUID(uuidString: "6A1C0A52-1F0E-4C55-9C3B-4B7E4B0D1A04")!
    private static let noPullRequestTaskID = UUID(uuidString: "6A1C0A52-1F0E-4C55-9C3B-4B7E4B0D1A05")!

    /// The coordinator's review notes, as its instructions tell it to
    /// write them.
    static var reviewCardsMessage: String {
        """
        [Remote run build cache cleanup](toastty://task/\(reviewTaskID.uuidString)) is ready for your review.

        ```toastty-cards
        {"cards": [
          {"id": "review-506", "task": "\(reviewTaskID.uuidString)", "kind": "review",
           "text": "- **Changes:** 419 changed lines in the remote test scripts, no app code.\\n- **Proof:** a passed, a failed and two cancelled runs on the Mac mini left no build cache.\\n- **Not covered:** a run that the Mac mini's restart stops.\\n- **For you:** merge it before the next release."},
          {"id": "review-512", "task": "\(blockedTaskID.uuidString)", "kind": "review",
           "text": "- **Changes:** the Quick Entry snapshot test passes again.\\n- **For you:** GitHub reports a failing check, so I do not suggest a merge."},
          {"id": "review-dot", "task": "\(noPullRequestTaskID.uuidString)", "kind": "review",
           "text": "- **Changes:** the dot follows the last answer's read time.\\n- **Not covered:** a relaunch resets that time."}
        ]}
        ```
        """
    }

    static var closedCardsMessage: String {
        """
        Two more.

        ```toastty-cards
        [{"id": "review-498", "task": "\(mergedTaskID.uuidString)", "kind": "review", "text": "The terminal no longer dies at the compact dialog."},
         {"id": "review-gone", "task": "\(unknownTaskID.uuidString)", "kind": "review", "text": "A task that this Mac does not have."}]
        ```
        """
    }

    static func reviewCardTasks() -> [UUID: RemoteTaskSummary] {
        func pullRequest(_ number: Int, _ state: RemoteTaskPullRequestState, _ checks: RemoteTaskPullRequestChecks?) -> RemoteTaskPullRequest {
            RemoteTaskPullRequest(number: number, url: URL(string: "https://github.com/example/toastty/pull/\(number)")!, state: state, checks: checks)
        }
        func task(
            _ id: UUID, _ title: String, group: RemoteTaskGroup, pullRequest: RemoteTaskPullRequest?,
            control: RemoteTaskMergeControl?, scratchpads: [String] = []
        ) -> RemoteTaskSummary {
            RemoteTaskSummary(
                id: id, title: title, group: group, mark: group == .needsYou ? .review : .done,
                statusLine: "Ready for review", stageTitle: "Needs you", stageReason: "a pull request waits",
                taskSpaceWorkspaceID: UUID(), pullRequest: pullRequest, activityAt: Date(timeIntervalSince1970: 0),
                mergeControl: control,
                scratchpads: scratchpads.map { RemoteTaskScratchpad(documentID: UUID(), title: $0) }
            )
        }
        return [
            reviewTaskID: task(reviewTaskID, "Remote run build cache cleanup", group: .needsYou,
                               pullRequest: pullRequest(506, .open, .passing),
                               control: RemoteTaskMergeControl(kind: .merge, title: "Merge PR #506",
                                                               action: RemoteTaskActionItem(action: .merge, title: "Merge PR #506")),
                               scratchpads: ["Verification report"]),
            blockedTaskID: task(blockedTaskID, "Fix the Quick Entry snapshot test", group: .needsYou,
                                pullRequest: pullRequest(512, .open, .failing),
                                control: RemoteTaskMergeControl(kind: .openPullRequest, title: "Open PR #512", detail: "Checks failing",
                                                                menu: [RemoteTaskActionItem(action: .merge, title: "Merge PR #512")])),
            mergedTaskID: task(mergedTaskID, "Coordinator terminal dead at compact dialog", group: .toShip,
                               pullRequest: pullRequest(498, .merged, nil), control: nil),
            noPullRequestTaskID: task(noPullRequestTaskID, "Where the unread dot comes from", group: .needsYou,
                                      pullRequest: nil,
                                      control: RemoteTaskMergeControl(kind: .completeTask, title: "Complete Task",
                                                                      action: RemoteTaskActionItem(action: .markDone, title: "Complete Task")),
                                      scratchpads: ["Where the dot comes from", "Read times of 200 answers, with the ones that the dot missed",
                                                    "Dot colors: options", "First notes", "Old sketch"]),
        ]
    }

    static var reviewCardChips: ConversationLinkPresenter {
        .taskChips(reviewCardTasks().mapValues { task in
            ConversationLinkChip(
                markColor: task.group == .needsYou
                    ? ConversationChipColor(red: 110 / 255, green: 159 / 255, blue: 230 / 255)
                    : ConversationChipColor(red: 185 / 255, green: 140 / 255, blue: 224 / 255),
                title: ConversationLinkChip.taskTitle(task.title),
                detail: task.pullRequest.map { "#\($0.number)" }
            )
        })
    }

    /// The coordinator's review cards draw from the tasks' records in a
    /// chat that draws cards, and as the block's text in any other chat.
    /// The images are the cards' evidence at the full view's and the
    /// dock's widths; the chat's live check clicks them.
    func testTheCoordinatorsReviewCardsDrawFromTheTasksRecords() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let rows = [
            Self.row(1, .userMessage(text: "What waits for me?", origin: .local)),
            Self.row(2, .assistantMessage(text: Self.reviewCardsMessage, phase: .final)),
            Self.row(3, .assistantMessage(text: Self.closedCardsMessage, phase: .final)),
        ]
        let state = ToasttyConversationPresentationState(rows: rows, phase: .live, revision: .initial, historyTruncated: false)
        let cards = ToasttyMessageCards(
            tasks: Self.reviewCardTasks(),
            canActOnTasks: true,
            actions: ToasttyMessageCardActions(run: { _, _ in }, openScratchpad: { _, _ in })
        )
        func transcript(cards: ToasttyMessageCards?) -> some View {
            ToasttyTranscriptView(
                state: state,
                isSubmitting: false,
                readAcknowledgementEpoch: nil,
                jumpToLiveEdgeRequest: .constant(0),
                canAcknowledgeRead: false,
                options: Self.coordinatorOptions,
                replyToMessage: { _ in }
            )
            .toasttyMessageCards(cards)
            .environment(\.conversationLinkPresenter, Self.reviewCardChips)
        }
        func shownTexts(_ hostingView: NSView) -> String {
            Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self).map(\.string).joined(separator: "\n")
        }

        // A chat that draws no cards shows the block as it is written.
        let (plainView, plainWindow) = Self.host(transcript(cards: nil), size: CGSize(width: 620, height: 900))
        XCTAssertTrue(shownTexts(plainView).contains("\"id\": \"review-506\""))
        plainWindow.close()

        for (name, size) in [
            ("conversation-ui-macos-review-cards", CGSize(width: 620, height: 900)),
            ("conversation-ui-macos-review-cards-dock", CGSize(width: 380, height: 1180)),
        ] {
            let (hostingView, window) = Self.host(transcript(cards: cards), size: size)
            defer { window.close() }
            let shown = shownTexts(hostingView)
            XCTAssertTrue(shown.contains("419 changed lines in the remote test scripts"), shown)
            XCTAssertTrue(shown.contains("the dot follows the last answer's read time"), shown)
            // The labeled lines all show: a list at the start of a card's
            // text does not fold after its first line.
            for line in [
                "Changes: 419 changed lines", "Proof: a passed, a failed", "Not covered: a run that",
                "For you: merge it before the next release",
            ] {
                XCTAssertTrue(shown.contains(line), "\(line) in \(shown)")
            }
            // The closed card keeps its note folded, and the plain card
            // shows its text.
            XCTAssertFalse(shown.contains("no longer dies at the compact dialog"), shown)
            XCTAssertTrue(shown.contains("A task that this Mac does not have."), shown)
            XCTAssertFalse(shown.contains("\"kind\": \"review\""), "The cards replace the block's text: \(shown)")
            try keep(Self.snapshot(hostingView), name: name)
        }
    }

    // MARK: - Stopped and released cards, notes, and the count

    private static let setupFailedTaskID = UUID(uuidString: "6A1C0A52-1F0E-4C55-9C3B-4B7E4B0D1A11")!
    private static let terminalTaskID = UUID(uuidString: "6A1C0A52-1F0E-4C55-9C3B-4B7E4B0D1A12")!
    private static let releaseTaskID = UUID(uuidString: "6A1C0A52-1F0E-4C55-9C3B-4B7E4B0D1A13")!
    private static let newTaskID = UUID(uuidString: "6A1C0A52-1F0E-4C55-9C3B-4B7E4B0D1A14")!

    /// The coordinator's notes and its stopped and released cards, as its
    /// instructions tell it to write them.
    static var stoppedCardsMessage: String {
        """
        [Share the Minecraft mods site](toastty://task/\(terminalTaskID.uuidString)) did not start: Codex waits in its terminal. [Composer blank line](toastty://task/\(setupFailedTaskID.uuidString)) stopped: its setup failed twice.

        ```toastty-cards
        {"cards": [
          {"id": "note-498", "task": "\(mergedTaskID.uuidString)", "kind": "note",
           "text": "You merged PR 498: [Coordinator terminal dead at compact dialog](toastty://task/\(mergedTaskID.uuidString))."},
          {"id": "note-new", "task": "\(newTaskID.uuidString)", "kind": "note", "text": "New task: Claude, Opus 5.5, high."},
          {"id": "note-yes", "task": "\(reviewTaskID.uuidString)", "kind": "note",
           "text": "Your yes went to [Remote run build cache cleanup](toastty://task/\(reviewTaskID.uuidString)).\\n\\nIt keeps the cache for a passed run."},
          {"id": "stopped-terminal", "task": "\(terminalTaskID.uuidString)", "kind": "stopped",
           "text": "Codex asks in the task's terminal whether to trust the folder. Select \\"Trust and continue\\" there."},
          {"id": "stopped-setup", "task": "\(setupFailedTaskID.uuidString)", "kind": "stopped",
           "text": "Setup failed twice: `create_hook` exited 1 because `tuist install` failed. Retry once the network is back."},
          {"id": "released-0101", "task": "\(releaseTaskID.uuidString)", "kind": "released",
           "text": "Shipped [Coordinator terminal dead at compact dialog](toastty://task/\(mergedTaskID.uuidString)) and two more tasks."}
        ]}
        ```
        """
    }

    static func stoppedCardTasks() -> [UUID: RemoteTaskSummary] {
        var tasks = reviewCardTasks()
        tasks[terminalTaskID] = RemoteTaskSummary(
            id: terminalTaskID, title: "Share the Minecraft mods site", group: .needsYou,
            statusLine: "Codex may be waiting in its terminal", stageTitle: "Needs you",
            stageReason: "the agent has not started its first prompt", taskSpaceWorkspaceID: UUID(),
            activityAt: Date(timeIntervalSince1970: 0),
            mergeControl: RemoteTaskMergeControl(kind: .archive, title: "Archive Task…"),
            actions: [RemoteTaskActionItem(action: .archive, title: "Archive…")], attention: .startWaitsInTerminal
        )
        tasks[setupFailedTaskID] = RemoteTaskSummary(
            id: setupFailedTaskID, title: "Composer blank line", group: .needsYou, statusLine: "⚠ setup failed",
            stageTitle: "Needs you", stageReason: "create_hook exited 1", activityAt: Date(timeIntervalSince1970: 0),
            actions: [RemoteTaskActionItem(action: .retry, title: "Retry Setup")], attention: .setupFailed
        )
        tasks[releaseTaskID] = RemoteTaskSummary(
            id: releaseTaskID, title: "Release toastty", group: .done, mark: .done, statusLine: "Done",
            stageTitle: "Done", stageReason: "marked done", activityAt: Date(timeIntervalSince1970: 0),
            release: RemoteTaskRelease(tags: ["v0.10.1", "ios-v0.1.0"])
        )
        tasks[newTaskID] = RemoteTaskSummary(
            id: newTaskID, title: "Fix the Quick Entry snapshot test", group: .running, mark: .starting,
            statusLine: "Setting up", stageTitle: "Starting", stageReason: "Setting up", activityAt: Date(timeIntervalSince1970: 0)
        )
        return tasks
    }

    /// The coordinator's notes, stopped cards and released card draw from
    /// the tasks' records, and the count over the transcript's bottom
    /// counts the cards that wait. The images are the evidence at the full
    /// view's and the dock's widths.
    func testTheCoordinatorsStoppedAndReleasedCardsAndNotesDraw() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let rows = [
            Self.row(1, .userMessage(text: "What waits for me?", origin: .local)),
            Self.row(2, .assistantMessage(text: Self.reviewCardsMessage, phase: .final)),
            Self.row(3, .assistantMessage(text: Self.stoppedCardsMessage, phase: .final)),
        ]
        let state = ToasttyConversationPresentationState(rows: rows, phase: .live, revision: .initial, historyTruncated: false)
        let cards = ToasttyMessageCards(
            tasks: Self.stoppedCardTasks(), canActOnTasks: true, actions: ToasttyMessageCardActions(run: { _, _ in })
        )
        // The review that can merge, the one with no pull request, the one
        // that GitHub holds, and the two stops.
        XCTAssertEqual(cards.waitingCards(in: state.preparedTranscript.cardBlocks)?.count, 5)

        // The stage colors of the sidebar: review, stopped, to ship, done.
        let chips = Self.stoppedCardTasks().mapValues { task in
            let color = switch (task.group, task.attention?.isStop == true) {
            case (.needsYou, true): ConversationChipColor(red: 229 / 255, green: 92 / 255, blue: 92 / 255)
            case (.needsYou, false): ConversationChipColor(red: 110 / 255, green: 159 / 255, blue: 230 / 255)
            case (.toShip, _): ConversationChipColor(red: 185 / 255, green: 140 / 255, blue: 224 / 255)
            default: ConversationChipColor(red: 124 / 255, green: 196 / 255, blue: 127 / 255)
            }
            return ConversationLinkChip(markColor: color, title: ConversationLinkChip.taskTitle(task.title))
        }
        for (name, size) in [
            ("conversation-ui-macos-stopped-cards", CGSize(width: 620, height: 1500)),
            ("conversation-ui-macos-stopped-cards-dock", CGSize(width: 380, height: 1900)),
        ] {
            let (hostingView, window) = Self.host(
                ToasttyTranscriptView(
                    state: state,
                    isSubmitting: false,
                    readAcknowledgementEpoch: nil,
                    jumpToLiveEdgeRequest: .constant(0),
                    canAcknowledgeRead: false,
                    options: Self.coordinatorOptions,
                    replyToMessage: { _ in }
                )
                .toasttyMessageCards(cards)
                .environment(\.conversationLinkPresenter, .taskChips(chips)),
                size: size
            )
            defer { window.close() }
            let shown = Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self).map(\.string).joined(separator: "\n")
            XCTAssertTrue(shown.contains("Codex asks in the task's terminal whether to trust the folder."), shown)
            XCTAssertTrue(shown.contains("Setup failed twice"), shown)
            XCTAssertTrue(shown.contains("and two more tasks."), shown)
            // A note is one line until it opens.
            XCTAssertFalse(shown.contains("It keeps the cache for a passed run."), shown)
            XCTAssertFalse(shown.contains("\"kind\": \"stopped\""), "The cards replace the block's text: \(shown)")
            try keep(Self.snapshot(hostingView), name: name)
        }
    }

    // MARK: - Question cards

    private static let questionTaskID = UUID(uuidString: "6A1C0A52-1F0E-4C55-9C3B-4B7E4B0D1B01")!
    private static let doneQuestionTaskID = UUID(uuidString: "6A1C0A52-1F0E-4C55-9C3B-4B7E4B0D1B02")!
    private static let questionRequestIDs = (1...6).map { UUID(uuidString: "6A1C0A52-1F0E-4C55-9C3B-4B7E4B0D1C0\($0)")! }

    /// A task's choice question as the coordinator's instructions tell it
    /// to pass it on, then one card for each way that a question ends.
    static var questionCardsMessage: String {
        let ids = questionRequestIDs.map(\.uuidString)
        return """
            [Right panel maximize toggle](toastty://task/\(questionTaskID.uuidString)) asks you to choose.

            ```toastty-cards
            {"cards": [
              {"id": "q-open", "task": "\(questionTaskID.uuidString)", "kind": "question", "request": "\(ids[0])",
               "text": "- **Changes:** A adds a shortcut and a button; B adds a new shortcut; C uses the resize edge.\\n- **Proof:** mockups of all three in its Scratchpad.\\n- **For you:** pick A: it matches the left sidebar's shortcut.",
               "questions": [
                 {"text": "Which shortcut?", "choices": ["A: ⌘⇧F when the panel has focus, plus a ⤢ button", "B: a new shortcut, ⌥⌘B", "C: double-click the resize edge"], "suggested": "A: ⌘⇧F when the panel has focus, plus a ⤢ button"},
                 {"text": "Also cover the left sidebar?", "choices": ["Yes", "No"], "suggested": "No"}]}
            ]}
            ```
            """
    }

    static var closedQuestionCardsMessage: String {
        let ids = questionRequestIDs.map(\.uuidString)
        func card(_ id: String, _ task: UUID, _ request: String) -> String {
            #"{"id": "\#(id)", "task": "\#(task.uuidString)", "kind": "question", "request": "\#(request)", "text": "Earlier question.", "choices": ["Tasks", "Sessions"]}"#
        }
        return """
            Earlier questions.

            ```toastty-cards
            [\(card("q-sent", questionTaskID, ids[1])),
             \(card("q-waits", questionTaskID, ids[2])),
             \(card("q-in-task", questionTaskID, ids[3])),
             \(card("q-newer", questionTaskID, ids[4])),
             \(card("q-done", doneQuestionTaskID, ids[5]))]
            ```
            """
    }

    static func questionCardTasks() -> [UUID: RemoteTaskSummary] {
        let ids = questionRequestIDs
        return [
            questionTaskID: RemoteTaskSummary(
                id: questionTaskID, title: "Right panel maximize toggle", group: .needsYou, mark: .question,
                statusLine: "Asks: Which shortcut should maximize the right panel?", stageTitle: "Needs you",
                stageReason: "the agent asked a question", taskSpaceWorkspaceID: UUID(), activityAt: Date(timeIntervalSince1970: 0),
                question: RemoteTaskQuestion(id: ids[0], text: "Which shortcut should maximize the right panel, and should it cover the left sidebar?"),
                questionAnswers: [
                    RemoteTaskQuestionAnswer(requestID: ids[1], outcome: .card, answers: [.init(question: nil, choice: "Tasks")], delivery: .sent),
                    RemoteTaskQuestionAnswer(requestID: ids[2], outcome: .card, answers: [.init(question: nil, choice: "Sessions")], delivery: .queued),
                    RemoteTaskQuestionAnswer(requestID: ids[3], outcome: .inTask),
                ]
            ),
            doneQuestionTaskID: RemoteTaskSummary(
                id: doneQuestionTaskID, title: "Badge counts", group: .done, mark: .done, statusLine: "Done",
                stageTitle: "Done", stageReason: "marked done", activityAt: Date(timeIntervalSince1970: 0)
            ),
        ]
    }

    /// The coordinator's question cards draw from the tasks' records: one
    /// open card with its choices, the suggested ones chosen, and Send
    /// answers; and a closed line for each way that a question ends. The
    /// images are the cards' evidence at the full view's and the dock's
    /// widths; the chat's live check clicks them.
    func testTheCoordinatorsQuestionCardsDrawFromTheTasksRecords() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let rows = [
            Self.row(1, .userMessage(text: "What waits for me?", origin: .local)),
            Self.row(2, .assistantMessage(text: Self.closedQuestionCardsMessage, phase: .final)),
            Self.row(3, .assistantMessage(text: Self.questionCardsMessage, phase: .final)),
        ]
        let state = ToasttyConversationPresentationState(rows: rows, phase: .live, revision: .initial, historyTruncated: false)
        let tasks = Self.questionCardTasks()
        let cards = ToasttyMessageCards(tasks: tasks, canActOnTasks: true, actions: ToasttyMessageCardActions(run: { _, _ in }))
        // Only the open card waits; the closed lines above it do not count.
        let waiting = cards.waitingCards(in: state.preparedTranscript.cardBlocks)
        XCTAssertEqual(waiting?.count, 1)
        XCTAssertEqual(waiting?.oldestCardID, "q-open")
        let chips = ConversationLinkPresenter.taskChips(tasks.mapValues { task in
            ConversationLinkChip(
                markColor: task.group == .needsYou
                    ? ConversationChipColor(red: 232 / 255, green: 166 / 255, blue: 53 / 255)
                    : ConversationChipColor(red: 70 / 255, green: 165 / 255, blue: 126 / 255),
                title: ConversationLinkChip.taskTitle(task.title)
            )
        })
        for (name, size) in [
            ("conversation-ui-macos-question-cards", CGSize(width: 620, height: 1000)),
            ("conversation-ui-macos-question-cards-dock", CGSize(width: 380, height: 1300)),
        ] {
            let (hostingView, window) = Self.host(
                ToasttyTranscriptView(
                    state: state,
                    isSubmitting: false,
                    readAcknowledgementEpoch: nil,
                    jumpToLiveEdgeRequest: .constant(0),
                    canAcknowledgeRead: false,
                    options: Self.coordinatorOptions,
                    replyToMessage: { _ in }
                )
                .toasttyMessageCards(cards)
                .environment(\.conversationLinkPresenter, chips),
                size: size
            )
            defer { window.close() }
            let shown = Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self).map(\.string).joined(separator: "\n")
            // All three labeled lines show above the choices.
            for line in ["Changes: A adds a shortcut", "Proof: mockups of all three", "For you: pick A"] {
                XCTAssertTrue(shown.contains(line), "\(line) in \(shown)")
            }
            // Closed lines keep the coordinator's text folded.
            XCTAssertFalse(shown.contains("Earlier question."), shown)
            XCTAssertFalse(shown.contains("\"kind\": \"question\""), "The cards replace the block's text: \(shown)")
            try keep(Self.snapshot(hostingView), name: name)
        }
    }

    /// The user chooses in the coordinator's full view, opens the task to
    /// look at its mockup, and sends in the dock: from the card in the
    /// message, or from the one that its row above the message field opens.
    /// Each place draws its own card, and all of them send the user's choice,
    /// not the coordinator's suggestion.
    func testAChoiceMadeInTheFullViewIsSentFromTheDocksMessageAndFromItsRow() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        for sendsFromRow in [false, true] {
            try sendAChoiceMadeInTheFullView(fromRow: sendsFromRow)
        }
    }

    @available(macOS 15.0, *)
    private func sendAChoiceMadeInTheFullView(fromRow sendsFromRow: Bool) throws {
        final class Sent { var answers: [[String]] = [] }
        let sent = Sent()
        let selections = ToasttyOfferSelections()
        let waiting = ToasttyWaitingCardRowsState()
        let cards = ToasttyMessageCards(
            tasks: Self.questionCardTasks(), canActOnTasks: true,
            actions: ToasttyMessageCardActions(run: { _, _ in }, answer: { request in
                sent.answers.append(request.answers.map(\.choice))
                return nil
            })
        )
        // The full view's transcript, whose height leaves room for the card.
        let size = CGSize(width: 620, height: 700)
        func chat(generation: UInt64, showsRows: Bool) throws -> (NSHostingView<some View>, NSWindow) {
            let row = Self.row(1, .assistantMessage(text: Self.questionCardsMessage, phase: .final), generation: generation)
            let message = try XCTUnwrap(ToasttyCardMessage(
                event: ConversationEvent(
                    conversationID: RemoteConversationID(rawValue: row.id.conversationID), sequence: 1, eventID: "event-1",
                    timestamp: row.timestamp, provider: .claude,
                    payload: .assistantMessage(ConversationAssistantMessagePayload(text: Self.questionCardsMessage, phase: .final))
                ),
                projectionRunID: RemoteProjectionRunID(rawValue: row.id.projectionRunID), projectionGeneration: generation
            ))
            let (view, window) = Self.host(
                VStack(spacing: 0) {
                    ToasttyTranscriptView(
                        state: ToasttyConversationPresentationState(
                            rows: [row], phase: .live, revision: .initial, historyTruncated: false
                        ),
                        isSubmitting: false, readAcknowledgementEpoch: nil, jumpToLiveEdgeRequest: .constant(0),
                        canAcknowledgeRead: false, options: Self.coordinatorOptions
                    )
                    if showsRows {
                        ToasttyWaitingCardRowsView(
                            state: waiting, messages: [message], requests: [], requestEnding: { _ in nil },
                            chatHeight: size.height, savedHeight: nil, saveHeight: { _ in }, maximumContentWidth: 620,
                            showsQuestions: false, reply: { _ in }, showInChat: { _, _ in {} }, requestCard: { _ in EmptyView() }
                        )
                    }
                }
                .environment(selections)
                .toasttyMessageCards(cards),
                size: size
            )
            // A click reaches SwiftUI only in a window that is on screen. Off
            // the visible screen, so the real pointer never moves over it.
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.makeKeyAndOrderFront(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            return (view, window)
        }
        let (fullView, fullWindow) = try chat(generation: 1, showsRows: false)
        var send = try XCTUnwrap(Self.lowestAmberButton(in: Self.snapshot(fullView), size: size), "No Send answers")
        // The card's last row of choices, "C: double-click the resize edge",
        // is above the side question and Send answers.
        let choice = CGPoint(x: size.width / 2, y: send.y - 68)
        try click(choice, in: fullView, window: fullWindow, size: size)
        try keep(Self.snapshot(fullView), name: "conversation-ui-macos-question-card-chosen")
        XCTAssertEqual(Array(selections.questionChoices.values), [2], "The click chooses C")
        fullWindow.close()

        // While no view shows the chat, Toastty can drop what it read. It
        // reads the conversation again for the dock, with new rows.
        let (dock, dockWindow) = try chat(generation: 2, showsRows: sendsFromRow)
        defer { dockWindow.close() }
        if sendsFromRow {
            let row = try XCTUnwrap(waiting.rows.last)
            // The arrow at the end of the lowest row.
            try click(CGPoint(x: size.width - 19, y: size.height - 15), in: dock, window: dockWindow, size: size)
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            XCTAssertEqual(waiting.openID, row.id, "The arrow opens the question's card")
            send = try XCTUnwrap(Self.lowestAmberButton(in: Self.snapshot(dock), size: size), "No Send answers in the row's card")
        }
        try keep(Self.snapshot(dock), name: "conversation-ui-macos-question-card-next-\(sendsFromRow ? "row" : "transcript")")
        try click(send, in: dock, window: dockWindow, size: size)
        let deadline = Date().addingTimeInterval(2)
        while sent.answers.isEmpty, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(sent.answers, [["C: double-click the resize edge", "No"]])
    }

    /// A question that the user answers in their own words: in the chat, and
    /// from its row above the message field, at the mockup page's widths. The
    /// card has Reply and nothing to send, and Reply quotes the question.
    func testAQuestionInTheUsersOwnWordsHasReplyInTheChatAndInItsRowsCard() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let request = UUID()
        let task = RemoteTaskSummary(
            id: UUID(), title: "Shared pages on the phone", group: .needsYou, mark: .question, statusLine: "Asks",
            stageTitle: "Needs you", stageReason: "the agent asked a question", taskSpaceWorkspaceID: UUID(),
            activityAt: Date(timeIntervalSince1970: 0),
            question: RemoteTaskQuestion(id: request, text: "What should Home call the pages that other people shared with you?")
        )
        let text = """
            [\(task.title)](toastty://task/\(task.id.uuidString)) needs a name from you.

            ```toastty-cards
            [{"id": "q-name", "task": "\(task.id.uuidString)", "kind": "question", "request": "\(request.uuidString)",
              "text": "- **For you:** type a name. The task suggests “Shared with me”."}]
            ```
            """
        let cards = ToasttyMessageCards(tasks: [task.id: task], canActOnTasks: true, actions: ToasttyMessageCardActions(run: { _, _ in }))
        let chips = ConversationLinkPresenter.taskChips([task.id: ConversationLinkChip(
            markColor: ConversationChipColor(red: 232 / 255, green: 166 / 255, blue: 53 / 255), title: task.title
        )])
        var options = Self.coordinatorOptions
        options.maximumContentWidth = 760
        for (name, size) in [("dock", CGSize(width: 360, height: 720)), ("full-view", CGSize(width: 1180, height: 660))] {
            let waiting = ToasttyWaitingCardRowsState()
            var replies: [String] = []
            let row = Self.row(1, .assistantMessage(text: text, phase: .final))
            let message = try XCTUnwrap(ToasttyCardMessage(
                event: ConversationEvent(
                    conversationID: RemoteConversationID(rawValue: row.id.conversationID), sequence: 1, eventID: "event-1",
                    timestamp: row.timestamp, provider: .claude,
                    payload: .assistantMessage(ConversationAssistantMessagePayload(text: text, phase: .final))
                ),
                projectionRunID: RemoteProjectionRunID(rawValue: row.id.projectionRunID), projectionGeneration: 1
            ))
            let (view, window) = Self.host(
                VStack(spacing: 0) {
                    ToasttyTranscriptView(
                        state: ToasttyConversationPresentationState(
                            rows: [row], phase: .live, revision: .initial, historyTruncated: false
                        ),
                        isSubmitting: false, readAcknowledgementEpoch: nil, jumpToLiveEdgeRequest: .constant(0),
                        canAcknowledgeRead: false, options: options, replyToMessage: { _ in }
                    )
                    ToasttyWaitingCardRowsView(
                        state: waiting, messages: [message], requests: [], requestEnding: { _ in nil },
                        chatHeight: size.height, savedHeight: nil, saveHeight: { _ in }, maximumContentWidth: 760,
                        showsQuestions: size.width > 600, reply: { replies.append($0.text) }, showInChat: { _, _ in {} },
                        requestCard: { _ in EmptyView() }
                    )
                }
                .toasttyMessageCards(cards)
                .environment(\.conversationLinkPresenter, chips),
                size: size
            )
            defer { window.close() }
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.makeKeyAndOrderFront(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            let closed = try Self.snapshot(view)
            try keep(closed, name: "conversation-ui-macos-own-words-question-\(name)")
            XCTAssertNil(Self.lowestAmberButton(in: closed, size: size), "The card has nothing to send")

            // The arrow at the end of the row, then Reply: the lowest button
            // of the card, above the line that closes it.
            let column = min(size.width, 792)
            let left = (size.width - column) / 2
            try click(CGPoint(x: left + column - 19, y: size.height - 15), in: view, window: window, size: size)
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            XCTAssertNotNil(waiting.openID, "The arrow opens the question's card")
            let opened = try Self.snapshot(view)
            try keep(opened, name: "conversation-ui-macos-own-words-question-\(name)-row")
            XCTAssertNil(Self.lowestAmberButton(in: opened, size: size), "The row's card has nothing to send")
            try click(
                CGPoint(x: left + ToasttyWaitingCardMetrics.sidePadding + 30, y: size.height - 31 - 11 - CardMetrics.buttonHeight / 2),
                in: view, window: window, size: size
            )
            XCTAssertEqual(replies, [CoordinatorMessageHeader.taskQuestionQuote(
                taskID: task.id, title: task.title, question: try XCTUnwrap(task.question?.text)
            )], "Reply quotes the card's question")
        }
    }

    /// The middle of the lowest amber button, from the top left: a card's
    /// main button. Amber text, such as the count of waiting cards, has no
    /// solid line of the button's width.
    private static func lowestAmberButton(in bitmap: NSBitmapImageRep, size: CGSize) -> CGPoint? {
        let scale = CGFloat(bitmap.pixelsWide) / size.width
        for y in stride(from: bitmap.pixelsHigh - 1, through: 0, by: -1) {
            var start = 0
            for x in 0...bitmap.pixelsWide {
                if x < bitmap.pixelsWide, let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   color.redComponent > 0.75, (0.5...0.75).contains(color.greenComponent), color.blueComponent < 0.4 {
                    continue
                }
                if CGFloat(x - start) > 80 * scale {
                    // The button is `buttonHeight` tall; this is its lowest line.
                    return CGPoint(x: CGFloat(start + x) / 2 / scale, y: CGFloat(y) / scale - CardMetrics.buttonHeight / 2)
                }
                start = x + 1
            }
        }
        return nil
    }

    /// The line of an answered card: the answer that the agent took, and
    /// where it was given, as the Mac and as an iPhone name it.
    func testAnAnsweredCardsLineNamesTheAnswerAndThePlace() {
        typealias Text = ToasttyInteractionOutcomeText
        XCTAssertEqual(Text.decision(optionID: "allow", label: "Allow once"), "Allowed once")
        XCTAssertEqual(Text.decision(optionID: "deny", label: "Deny"), "Denied")
        XCTAssertEqual(
            Text.decision(optionID: "always:0", label: "Always allow Bash(git push:*)"),
            "Always allowed: Bash(git push:*)"
        )
        // An "always" option with other words keeps them.
        XCTAssertEqual(
            Text.decision(optionID: "always:1", label: "Allow all edits this session"),
            "Allow all edits this session"
        )

        let phoneID = UUID()
        let phone = RemoteInteractionAnswerer.device(id: phoneID, name: "Work iPhone")
        func place(_ answerer: RemoteInteractionAnswerer?, _ reader: ToasttyAnsweringDevice, _ id: UUID? = nil) -> String? {
            Text.place(of: answerer, reader: reader, readerDeviceID: id)
        }
        XCTAssertEqual(place(.mac, .mac), "on this Mac")
        XCTAssertEqual(place(.mac, .phone, phoneID), "on the Mac")
        XCTAssertEqual(place(phone, .phone, phoneID), "on this iPhone")
        XCTAssertEqual(place(phone, .phone, UUID()), "on Work iPhone")
        // A phone that does not know its own ID names the device.
        XCTAssertEqual(place(phone, .phone), "on Work iPhone")
        XCTAssertEqual(place(phone, .mac), "on Work iPhone")
        XCTAssertEqual(place(.init(kind: RemoteInteractionAnswerer.deviceKind, deviceName: " "), .mac), "on another device")
        // No answerer, or a kind that this app does not know: no place.
        XCTAssertNil(place(nil, .mac))
        XCTAssertNil(place(.init(kind: "watch"), .phone, phoneID))

        XCTAssertEqual(Text.line("Denied", place: "on the Mac"), "Denied · on the Mac")
        XCTAssertEqual(Text.line("Denied", place: nil), "Denied")

        // The card names the conversation's agent, and "the agent" for one
        // that it has no name for.
        XCTAssertEqual(Text.accepted(by: .claude), "Claude accepted")
        XCTAssertEqual(Text.accepted(by: .codex), "Codex accepted")
        XCTAssertEqual(Text.accepted(by: .pi), "The agent accepted")
        XCTAssertEqual(Text.answerSent(waitingFor: .codex), "Answer sent · waiting for Codex")
        XCTAssertEqual(Text.decisionSent("Allow once", waitingFor: .codex), "Sent · Allow once · waiting for Codex")
        XCTAssertEqual(Text.decisionSent(nil, waitingFor: .claude), "Sent · decision · waiting for Claude")
        XCTAssertEqual(Text.answerSent(waitingFor: .pi), "Answer sent · waiting for the agent")
    }

    /// A resolution that names the answer and who gave it reaches its card,
    /// and only that card: not one that a newer request for the same tool
    /// call replaced, and not a withdrawn one. The Mac's and the iPhone's
    /// transcript draw the cards for visual review.
    func testAnsweredCardsShowTheDecisionFromTheirResolution() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let phoneID = UUID()
        let phone = RemoteInteractionAnswerer.device(id: phoneID, name: "Work iPhone")
        let tablet = RemoteInteractionAnswerer.device(id: UUID(), name: "Studio iPad")
        var events: [ConversationEvent] = []
        func append(_ payload: ConversationEventPayload) {
            events.append(ConversationEvent(
                conversationID: RemoteConversationID(rawValue: Self.conversationID),
                sequence: UInt64(events.count + 1),
                eventID: "answered-card-\(events.count + 1)",
                timestamp: Date(),
                provider: .claude,
                payload: payload
            ))
        }
        func present(_ call: String, command: String, always: String? = nil) -> RemotePendingInteraction.ID {
            let id = RemotePendingInteraction.ID(rawValue: "claude:call:\(call)")
            var options = [RemotePendingInteraction.Option(id: "allow", label: "Allow once")]
            if let always { options.append(.init(id: "always:0", label: "Always allow \(always)", detail: "Until this Claude session ends")) }
            options.append(.init(id: "deny", label: "Deny", detail: "Stops Claude so you can say what to do instead"))
            let decision = RemoteInteractionQuestion(id: "decision", header: "Bash", question: command, options: options)
            append(.interactionPresented(RemotePendingInteraction(
                id: id,
                kind: .permission,
                providerCallID: call,
                prompt: "Claude Code asks to use Bash",
                options: options,
                inputEpoch: RemoteInputEpoch(bindingID: UUID(), counter: 1),
                presentedAt: Date(),
                questions: [decision],
                responseID: "request-\(events.count)",
                permission: RemotePermissionRequestDetail(toolName: "Bash", preview: command)
            )))
            return id
        }
        func resolve(
            _ id: RemotePendingInteraction.ID,
            _ option: String?,
            by answerer: RemoteInteractionAnswerer? = nil,
            as resolution: RemotePendingInteraction.State = .resolved
        ) {
            append(.interactionResolved(ConversationInteractionResolvedPayload(
                interactionID: id,
                resolution: resolution,
                answers: option.map { [RemoteInteractionAnswer(questionID: "decision", selectedOptionIDs: [$0])] },
                answeredBy: answerer
            )))
        }

        let allowed = present("allowed", command: "git status")
        resolve(allowed, "allow", by: .mac)
        let always = present("always", command: "git push origin main", always: "Bash(git push:*)")
        resolve(always, "always:0", by: phone)
        let denied = present("denied", command: "rm -rf build")
        resolve(denied, "deny", by: tablet)
        // Claude asks twice for one tool call; the answer is the newer one's.
        _ = present("again", command: "make test")
        let again = present("again", command: "make test")
        resolve(again, "allow", by: phone)
        // A resolution without the new fields: a terminal's agent, or an
        // older Mac.
        let plain = present("plain", command: "ls")
        resolve(plain, nil)
        // Claude Code withdrew the request.
        let withdrawn = present("withdrawn", command: "sleep 600")
        resolve(withdrawn, nil, as: .superseded)
        let questionID = RemotePendingInteraction.ID(rawValue: "claude:call:question")
        append(.interactionPresented(RemotePendingInteraction(
            id: questionID,
            kind: .question,
            providerCallID: "question",
            prompt: Self.decisionQuestion.question,
            inputEpoch: RemoteInputEpoch(bindingID: UUID(), counter: 1),
            presentedAt: Date(),
            questions: [Self.decisionQuestion],
            responseID: "request-question"
        )))
        append(.interactionResolved(ConversationInteractionResolvedPayload(
            interactionID: questionID,
            resolution: .resolved,
            answers: [RemoteInteractionAnswer(questionID: Self.decisionQuestion.id, selectedOptionIDs: ["main"])],
            answeredBy: phone
        )))
        // A later resolution without answers, as a tool's end makes one,
        // keeps the answer and who gave it.
        append(.interactionResolved(ConversationInteractionResolvedPayload(interactionID: questionID, resolution: .resolved)))

        let rows = ToasttyTranscriptRows.rows(
            from: events, projectionRunID: Self.projectionRunID, projectionGeneration: 1, interactions: .answerable
        )
        let cards = rows.compactMap { row -> ToasttyInteractionPresentation? in
            guard case .interaction(let card) = row.content else { return nil }
            return card
        }
        func summary(_ card: ToasttyInteractionPresentation) -> String {
            let option = card.interaction.answers?.first?.selectedOptionIDs.first ?? "-"
            let answerer = card.answeredBy.map { $0.deviceName ?? $0.kind } ?? "-"
            return "\(card.interaction.providerCallID ?? "?") \(card.interaction.state.rawValue) \(option) \(answerer)"
        }
        XCTAssertEqual(cards.map(summary), [
            "allowed resolved allow mac",
            "always resolved always:0 Work iPhone",
            "denied resolved deny Studio iPad",
            "again superseded - -",
            "again resolved allow Work iPhone",
            "plain resolved - -",
            "withdrawn superseded - -",
            "question resolved main Work iPhone",
        ])
        // No answered card takes another answer.
        XCTAssertTrue(cards.allSatisfy { $0.interaction.responseID == nil })
        // Only the card that a newer request replaced is marked so: it
        // shows nothing of the answer state that the host keeps for its ID.
        XCTAssertEqual(cards.filter(\.isReplaced).map(\.interaction.state), [.superseded])
        XCTAssertEqual(cards.filter(\.isReplaced).map(\.interaction.providerCallID), ["again"])

        let state = ToasttyConversationPresentationState(rows: rows, phase: .live, revision: .initial, historyTruncated: false)
        func transcript(options: ToasttyTranscriptOptions) -> some View {
            ToasttyTranscriptView(
                state: state,
                isSubmitting: false,
                readAcknowledgementEpoch: nil,
                jumpToLiveEdgeRequest: .constant(0),
                canAcknowledgeRead: false,
                options: options
            )
        }
        let size = CGSize(width: 460, height: 1_560)
        let (macView, macWindow) = Self.host(
            transcript(options: ToasttyTranscriptOptions(readOnlyInteractionMessage: "Answer in the terminal", answeringDevice: .mac)),
            size: size
        )
        let macBitmap = try Self.snapshot(macView)
        macWindow.close()
        XCTAssertGreaterThan(Self.sampledColorCount(in: macBitmap), 12)
        try keep(macBitmap, name: "conversation-ui-answered-cards-mac")

        let (phoneView, phoneWindow) = Self.host(
            transcript(options: ToasttyTranscriptOptions()).environment(\.toasttyReaderDeviceID, phoneID),
            size: size
        )
        let phoneBitmap = try Self.snapshot(phoneView)
        phoneWindow.close()
        XCTAssertGreaterThan(Self.sampledColorCount(in: phoneBitmap), 12)
        try keep(phoneBitmap, name: "conversation-ui-answered-cards-iphone-reader")
    }

    /// An agent can settle or withdraw one request for a tool call and ask
    /// again for the same call. The newer request is a new request: the
    /// earlier resolution does not close it, and it shows no decision.
    func testARequestAfterAResolutionIsANewRequest() {
        var events: [ConversationEvent] = []
        func append(_ payload: ConversationEventPayload) {
            events.append(ConversationEvent(
                conversationID: RemoteConversationID(rawValue: Self.conversationID),
                sequence: UInt64(events.count + 1),
                eventID: "reasked-\(events.count + 1)",
                timestamp: Date(),
                provider: .claude,
                payload: payload
            ))
        }
        let decision = RemoteInteractionQuestion(id: "decision", header: "Bash", question: "make", options: [
            .init(id: "allow", label: "Allow once"), .init(id: "deny", label: "Deny"),
        ])
        func present(_ call: String, request: String) -> RemotePendingInteraction.ID {
            let id = RemotePendingInteraction.ID(rawValue: "claude:call:\(call)")
            append(.interactionPresented(RemotePendingInteraction(
                id: id, kind: .permission, providerCallID: call, prompt: "Claude Code asks to use Bash",
                options: decision.options, inputEpoch: RemoteInputEpoch(bindingID: UUID(), counter: 1),
                presentedAt: Date(), questions: [decision], responseID: request,
                permission: RemotePermissionRequestDetail(toolName: "Bash", preview: "make")
            )))
            return id
        }
        // Withdrawn, then asked again.
        let withdrawn = present("withdrawn", request: "req-1")
        append(.interactionResolved(.init(interactionID: withdrawn, resolution: .superseded)))
        _ = present("withdrawn", request: "req-2")
        // Allowed on the Mac, then asked again.
        let settled = present("settled", request: "req-3")
        append(.interactionResolved(.init(
            interactionID: settled, resolution: .resolved,
            answers: [.init(questionID: "decision", selectedOptionIDs: ["allow"])], answeredBy: .mac
        )))
        _ = present("settled", request: "req-4")

        func cards(_ interactions: ToasttyTranscriptRows.Interactions) -> [String] {
            ToasttyTranscriptRows.rows(
                from: events, projectionRunID: Self.projectionRunID, projectionGeneration: 1, interactions: interactions
            ).compactMap { row -> String? in
                guard case .interaction(let card) = row.content else { return nil }
                let option = card.interaction.answers?.first?.selectedOptionIDs.first ?? "-"
                return [card.interaction.providerCallID ?? "?", card.interaction.state.rawValue,
                        card.interaction.responseID ?? "-", option, card.answeredBy?.kind ?? "-"].joined(separator: " ")
            }
        }
        // The iPhone's rows: the newer request takes the answer.
        XCTAssertEqual(cards(.answerable), [
            "withdrawn superseded - - -",
            "withdrawn pending req-2 - -",
            "settled superseded - - -",
            "settled pending req-4 - -",
        ])
        // The Mac's rows carry no response ID; its chat keeps the forms.
        XCTAssertEqual(cards(.shownOnly), [
            "withdrawn superseded - - -",
            "withdrawn pending - - -",
            "settled superseded - - -",
            "settled pending - - -",
        ])

        // The newer request's own resolution reaches its card.
        append(.interactionResolved(.init(
            interactionID: settled, resolution: .resolved,
            answers: [.init(questionID: "decision", selectedOptionIDs: ["deny"])],
            answeredBy: .device(id: UUID(), name: "Work iPhone")
        )))
        XCTAssertEqual(cards(.answerable).suffix(2), ["settled superseded - - -", "settled resolved - deny device"])
    }

    private static func host<Content: View>(_ content: Content, size: CGSize) -> (NSHostingView<some View>, NSWindow) {
        let hostingView = NSHostingView(rootView: content
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, .dark))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hostingView
        let deadline = Date().addingTimeInterval(0.8)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        hostingView.layoutSubtreeIfNeeded()
        return (hostingView, window)
    }

    private static func snapshot(_ view: NSView) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    private func keep(_ bitmap: NSBitmapImageRep, name: String) throws {
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        try Self.writeEvidence(png, name: name)
    }

    /// A wake turn the coordinator marked quiet folds whole under the
    /// host's line: its work and its answer show only when the line is open.
    /// The next wake, which is not quiet, shows its answer as usual.
    func testAQuietWakeFoldsItsWholeTurnUnderTheHostsLine() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let header = "[Toastty] Wake: this message is from Toastty, not from the user."
        let footer = "Read `toastty task list` for details."
        let quietDigest = [header, "- [Fix the login redirect](toastty://task/1): needsYou (agentFinished) at 2026-11-12T18:39:14Z", footer]
            .joined(separator: "\n")
        let nextDigest = [header, "- [Fix the unread dot](toastty://task/2): needsYou (review) at 2026-11-12T18:52:03Z", footer]
            .joined(separator: "\n")
        let rows = [
            Self.row(1, .hostMessage(.init(summary: "Toastty · 1 update · 10:39 AM", text: quietDigest, foldsTurn: true))),
            Self.row(2, .toolStarted(callID: "quiet-1", name: "Bash", detail: "toastty task list")),
            Self.row(3, .toolFinished(callID: "quiet-1", name: "Bash", outcome: .succeeded, detail: nil)),
            Self.row(4, .toolStarted(callID: "quiet-2", name: "Bash", detail: "toastty coordinator wake --clear --quiet")),
            Self.row(5, .toolFinished(callID: "quiet-2", name: "Bash", outcome: .succeeded, detail: nil)),
            Self.row(6, .assistantMessage(text: "Nothing needs you.", phase: .final)),
            Self.row(7, .hostMessage(.init(summary: "Toastty · 1 update · 10:52 AM", text: nextDigest))),
            Self.row(8, .toolStarted(callID: "next-1", name: "Bash", detail: "toastty task list")),
            Self.row(9, .toolFinished(callID: "next-1", name: "Bash", outcome: .succeeded, detail: nil)),
            Self.row(10, .assistantMessage(text: "Fix the unread dot is ready for your review.", phase: .final)),
        ]
        let state = ToasttyConversationPresentationState(rows: rows, phase: .live, revision: .initial, historyTruncated: false)
        let quietTurn = try XCTUnwrap(state.turns.first)
        XCTAssertTrue(quietTurn.foldsWholeTurn)
        XCTAssertEqual(quietTurn.toolCallCount, 2)
        XCTAssertTrue(quietTurn.workBlockIDs.contains { $0.rowID.sequence == 6 }, "The quiet turn's answer folds with its work")
        XCTAssertFalse(state.turns[1].foldsWholeTurn)
        XCTAssertFalse(state.turns[1].workBlockIDs.contains { $0.rowID.sequence == 10 }, "A normal turn's answer stays out of the fold")

        let size = CGSize(width: 560, height: 520)
        let transcript = ToasttyTranscriptView(
            state: state,
            isSubmitting: false,
            readAcknowledgementEpoch: .ready,
            jumpToLiveEdgeRequest: .constant(0),
            canAcknowledgeRead: false
        )
        let (hostingView, window) = Self.host(transcript, size: size)
        defer { window.close() }
        // A click reaches SwiftUI only in a window that is on screen. Off the
        // visible screen, so the real pointer never moves over it.
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        func shownTexts() -> [String] {
            Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self).map(\.string)
        }
        XCTAssertFalse(shownTexts().contains { $0.contains("Nothing needs you.") }, "The quiet answer shows while folded")
        XCTAssertTrue(shownTexts().contains { $0.contains("ready for your review") }, "The next wake's answer is hidden")
        let folded = try Self.snapshot(hostingView)
        try keep(folded, name: "coordinator-quiet-wake-folded")

        // The quiet turn's line is the topmost thing drawn. A click on it
        // opens the digest, the work and the answer.
        let lineY = try XCTUnwrap(Self.firstDrawnRow(in: folded, scale: hostingView.window?.backingScaleFactor ?? 2),
                                  "Nothing is drawn")
        try click(CGPoint(x: size.width / 2, y: lineY + 6), in: hostingView, window: window, size: size)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, shownTexts().contains(where: { $0.contains("Nothing needs you.") }) == false {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        // Let the opening animation end before the image.
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertTrue(shownTexts().contains { $0.contains("Nothing needs you.") }, "A click on the line does not open the quiet turn")
        XCTAssertTrue(shownTexts().contains { $0.contains("needsYou (agentFinished)") }, "The open line does not show the digest")
        XCTAssertTrue(shownTexts().contains { $0.contains("ready for your review") })
        try keep(try Self.snapshot(hostingView), name: "coordinator-quiet-wake-open")
    }

    /// Quiet wake turns in a row show as one line, "Toastty · 3 quiet
    /// checks · …", that opens into each turn's own line. Each line still
    /// opens its own turn, and keeps that state while the row closes and
    /// opens again. The user's message ends the row: the quiet turn after
    /// it keeps its own line.
    func testQuietWakeTurnsInARowShowAsOneLine() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let start = Calendar.current.date(bySettingHour: 10, minute: 39, second: 0, of: Date()) ?? Date()
        func minutes(_ count: Double) -> Date { start.addingTimeInterval(count * 60) }
        func quiet(_ sequence: UInt64, at time: Date) throws -> ToasttyTranscriptRow {
            let digest = "[Toastty] Wake: this message is from Toastty, not from the user.\n"
                + "- [Check \(sequence)](toastty://task/\(sequence)): running at 2026-11-19T18:00:00Z"
            var message = try XCTUnwrap(CoordinatorChatTranscript.hostMessage(
                digest, timeText: CoordinatorChatTranscript.timeText(time)
            ))
            message.foldsTurn = true
            return Self.row(sequence, .hostMessage(message), at: time)
        }
        let rows = try [
            quiet(1, at: minutes(0)),
            Self.row(2, .toolStarted(callID: "q1", name: "Bash", detail: "toastty task list"), at: minutes(0.1)),
            Self.row(3, .toolFinished(callID: "q1", name: "Bash", outcome: .succeeded, detail: nil), at: minutes(0.2)),
            Self.row(4, .assistantMessage(text: "Nothing needs you (1).", phase: .final), at: minutes(0.3)),
            quiet(5, at: minutes(13)),
            Self.row(6, .assistantMessage(text: "Nothing needs you (2).", phase: .final), at: minutes(13.3)),
            quiet(7, at: minutes(26)),
            Self.row(8, .assistantMessage(text: "Nothing needs you (3).", phase: .final), at: minutes(26.3)),
            Self.row(9, .userMessage(text: "Is the export task started?", origin: .local), at: minutes(30)),
            Self.row(10, .assistantMessage(text: "Yes, it runs with Codex.", phase: .final), at: minutes(30.3)),
            quiet(11, at: minutes(41)),
            Self.row(12, .assistantMessage(text: "Nothing needs you (4).", phase: .final), at: minutes(41.3)),
        ]
        let state = ToasttyConversationPresentationState(rows: rows, phase: .live, revision: .initial, historyTruncated: false)
        XCTAssertEqual(state.quietCheckRuns(runningTurnID: nil).map { $0.turnIDs.map(\.sequence) }, [[1, 5, 7]])

        let size = CGSize(width: 560, height: 520)
        let transcript = ToasttyTranscriptView(
            state: state,
            isSubmitting: false,
            readAcknowledgementEpoch: .ready,
            jumpToLiveEdgeRequest: .constant(0),
            canAcknowledgeRead: false,
            options: ToasttyTranscriptOptions(foldsRunningWork: true)
        )
        let (hostingView, window) = Self.host(transcript, size: size)
        defer { window.close() }
        // A click reaches SwiftUI only in a window that is on screen. Off the
        // visible screen, so the real pointer never moves over it.
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let scale = hostingView.window?.backingScaleFactor ?? 2
        func shownTexts() -> [String] {
            Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self).map(\.string)
        }
        func shownAnswers() -> [Int] {
            (1...4).filter { index in shownTexts().contains { $0.contains("Nothing needs you (\(index)).") } }
        }
        func settle() throws -> [ClosedRange<CGFloat>] {
            // Let the animation end before the image.
            RunLoop.main.run(until: Date().addingTimeInterval(0.8))
            hostingView.layoutSubtreeIfNeeded()
            return Self.drawnRows(in: try Self.snapshot(hostingView), scale: scale)
        }
        func clickRow(_ band: ClosedRange<CGFloat>) throws {
            try click(CGPoint(x: size.width / 2, y: (band.lowerBound + band.upperBound) / 2), in: hostingView, window: window, size: size)
        }

        // Closed: the row's line, the user's message, the answer, and the
        // quiet turn after the message on its own line.
        let closed = try settle()
        XCTAssertEqual(shownAnswers(), [], "A quiet answer shows while its row is closed")
        XCTAssertTrue(shownTexts().contains { $0.contains("Is the export task started?") })
        XCTAssertTrue(shownTexts().contains { $0.contains("Yes, it runs with Codex.") })
        XCTAssertEqual(closed.count, 4, "The row's line, the message, the answer and one quiet line: \(closed)")
        try keep(try Self.snapshot(hostingView), name: "coordinator-quiet-checks-closed")

        // A click opens the row into the three checks' own lines, closed.
        try clickRow(closed[0])
        let open = try settle()
        XCTAssertEqual(open.count, closed.count + 3, "The open row shows each check's line: \(open)")
        XCTAssertEqual(shownAnswers(), [], "Opening the row opens no check")
        try keep(try Self.snapshot(hostingView), name: "coordinator-quiet-checks-open")

        // The second check's line opens that check only.
        try clickRow(open[2])
        _ = try settle()
        XCTAssertEqual(shownAnswers(), [2])
        XCTAssertTrue(shownTexts().contains { $0.contains("[Check 5]") }, "The open check shows its digest")
        try keep(try Self.snapshot(hostingView), name: "coordinator-quiet-checks-one-open")

        // The row's line closes all of it, and opens it again as it was.
        try clickRow(open[0])
        let closedAgain = try settle()
        XCTAssertEqual(shownAnswers(), [])
        XCTAssertEqual(closedAgain.count, closed.count)
        try clickRow(closedAgain[0])
        _ = try settle()
        XCTAssertEqual(shownAnswers(), [2], "The check that was open opens with its row")
    }

    /// A quiet check that runs keeps its own line, which shows that the
    /// agent works, beside the row of the checks before it. Once its answer
    /// comes it joins the row, also while the agent still works, as when
    /// another device sees the next digest typed before its row comes: the
    /// working row at the end shows that the agent works.
    func testARunningQuietCheckKeepsItsOwnLineUntilItsAnswer() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        func quiet(_ sequence: UInt64) throws -> ToasttyTranscriptRow {
            var message = try XCTUnwrap(CoordinatorChatTranscript.hostMessage(
                "[Toastty] Wake: this message is from Toastty, not from the user.\n- Scheduled check.",
                timeText: "10:\(30 + sequence) AM"
            ))
            message.foldsTurn = true
            return Self.row(sequence, .hostMessage(message))
        }
        let earlier = try [
            quiet(1), Self.row(2, .assistantMessage(text: "Nothing needs you.", phase: .final)),
            quiet(3), Self.row(4, .assistantMessage(text: "Nothing needs you.", phase: .final)),
            quiet(5), Self.row(6, .toolStarted(callID: "q3", name: "Bash", detail: "./quiet-wake.sh 8")),
        ]
        let answered = earlier + [Self.row(7, .assistantMessage(text: "Nothing needs you.", phase: .final))]
        for (rows, name, runs) in [
            (earlier, "coordinator-quiet-checks-running", [[1, 3]]),
            (answered, "coordinator-quiet-checks-answered-while-working", [[1, 3, 5]]),
        ] as [([ToasttyTranscriptRow], String, [[UInt64]])] {
            let state = ToasttyConversationPresentationState(rows: rows, phase: .live, revision: .initial, historyTruncated: false)
            let size = CGSize(width: 560, height: 360)
            let transcript = ToasttyTranscriptView(
                state: state,
                isSubmitting: false,
                readAcknowledgementEpoch: .working,
                workingIndicator: ToasttyTranscriptWorkingIndicator(turnElapsed: .init(
                    secondsAtReceipt: 6, receivedAtMonotonicTime: ProcessInfo.processInfo.systemUptime
                )),
                jumpToLiveEdgeRequest: .constant(0),
                canAcknowledgeRead: false,
                options: ToasttyTranscriptOptions(foldsRunningWork: true)
            )
            let (hostingView, window) = Self.host(transcript, size: size)
            defer { window.close() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            let bitmap = try Self.snapshot(hostingView)
            try keep(bitmap, name: name)
            // Running: the row of two and the running check's line with its
            // spinner. Answered: the row of three and the working row. A
            // running check inside a closed row would leave one line and no
            // spinner; an answered one outside it, three lines.
            let drawn = Self.drawnRows(in: bitmap, scale: hostingView.window?.backingScaleFactor ?? 2)
            XCTAssertEqual(drawn.count, 2, "\(name): \(drawn)")
            XCTAssertTrue(Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self)
                .allSatisfy { $0.string.contains("Nothing needs you.") == false }, "\(name): a quiet answer shows")
            let runningTurnID = rows.count == earlier.count ? earlier[4].id : nil
            XCTAssertEqual(
                state.quietCheckRuns(runningTurnID: runningTurnID).map { $0.turnIDs.map(\.sequence) }, runs, name
            )
        }
    }

    /// In the coordinator's chat a wake turn is one line from its start to
    /// its end. The typed digest shows as its line before its row comes, not
    /// as Toastty's text. While the turn runs, that line is the only thing
    /// that shows that the agent works, and the work stays folded. When the
    /// turn ends only the answer is new. A click on the line opens the
    /// digest and the work, each tool call as one line.
    func testACoordinatorWakeTurnIsOneLineFromItsStartToItsEnd() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let header = "[Toastty] Wake: this message is from Toastty, not from the user."
        let digest = [header, "- [Fix the unread dot](toastty://task/1): readyForReview at 2026-11-19T22:01:04Z"]
            .joined(separator: "\n")
        let line = ToasttyHostMessagePresentation(
            summary: "Toastty · 1 update · 2:01 PM", title: "Toastty · 1 update", text: digest
        )
        let earlier = [
            Self.row(1, .assistantMessage(text: "**Tag pause:** the release task no longer needs the pause.", phase: .final)),
            Self.row(2, .hostMessage(.init(summary: "Toastty · 4 updates · 1:52 PM", title: "Toastty · 4 updates",
                                           text: header, foldsTurn: true))),
            Self.row(3, .toolStarted(callID: "quiet", name: "Bash", detail: "toastty task list")),
            Self.row(4, .toolFinished(callID: "quiet", name: "Bash", outcome: .succeeded, detail: nil)),
            Self.row(5, .assistantMessage(text: "Nothing needs you.", phase: .final)),
        ]
        let wake = [
            Self.row(6, .hostMessage(line)),
            Self.row(7, .assistantMessage(text: "Checking its pull request.", phase: .commentary)),
            Self.row(8, .toolStarted(callID: "checks", name: "Bash", detail: "gh pr checks 449")),
            Self.row(9, .toolFinished(callID: "checks", name: "Bash", outcome: .succeeded, detail: nil)),
        ]
        let answer = Self.row(10, .assistantMessage(text: "Fix the unread dot is ready for review.", phase: .final))
        let size = CGSize(width: 560, height: 460)

        func render(
            _ rows: [ToasttyTranscriptRow],
            sendItems: [ToasttySendPresentationItem] = [],
            working: Bool,
            options: ToasttyTranscriptOptions = Self.coordinatorOptions,
            name: String
        ) throws -> (texts: [String], spinners: Int) {
            let transcript = ToasttyTranscriptView(
                state: ToasttyConversationPresentationState(
                    rows: rows, sendItems: sendItems, phase: .live, revision: .initial, historyTruncated: false
                ),
                isSubmitting: false,
                readAcknowledgementEpoch: working ? .working : .ready,
                workingIndicator: working ? ToasttyTranscriptWorkingIndicator(turnElapsed: .init(
                    secondsAtReceipt: 16, receivedAtMonotonicTime: ProcessInfo.processInfo.systemUptime
                )) : nil,
                jumpToLiveEdgeRequest: .constant(0),
                canAcknowledgeRead: false,
                options: options
            )
            let (hostingView, window) = Self.host(transcript, size: size)
            defer { window.close() }
            try keep(Self.snapshot(hostingView), name: name)
            return (
                Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self).map(\.string),
                Self.descendants(of: hostingView, as: ToasttyLayerAnimationNSView.self).count
            )
        }

        // Toastty typed the digest; its row has not come yet.
        let typed = try render(earlier, sendItems: [ToasttySendPresentationItem(
            clientRequestID: "wake", text: digest, content: .optimistic(response: .accepted), hostMessage: line
        )], working: true, name: "coordinator-wake-typed")
        XCTAssertFalse(typed.texts.contains { $0.contains("[Toastty] Wake") }, "The typed digest shows raw")
        XCTAssertEqual(typed.spinners, 1)

        let running = try render(earlier + wake, working: true, name: "coordinator-wake-running")
        XCTAssertFalse(running.texts.contains { $0.contains("Checking its pull request") }, "Running work shows")
        XCTAssertFalse(running.texts.contains { $0.contains("[Toastty] Wake") })
        XCTAssertEqual(running.spinners, 1, "More than one thing says that the agent works")

        let answered = try render(earlier + wake + [answer], working: false, name: "coordinator-wake-answered")
        XCTAssertTrue(answered.texts.contains { $0.contains("ready for review") })
        XCTAssertFalse(answered.texts.contains { $0.contains("Checking its pull request") })
        XCTAssertEqual(answered.spinners, 0)

        // A digest and a message from `coordinator send` that wait show as
        // their lines, with the queue's caption and Remove.
        let waitingQueue = { (position: Int) in
            ToasttySendPresentationItem.Content.queued(ToasttyQueuedSendPresentation(
                position: position, attachmentCount: 0, isPaused: false, canSteer: false, canEdit: false
            ))
        }
        let waiting = try render(earlier + wake + [answer], sendItems: [
            ToasttySendPresentationItem(
                clientRequestID: "wake-2", text: digest, content: waitingQueue(1),
                hostMessage: ToasttyHostMessagePresentation(
                    summary: "Toastty · 1 update · waiting", title: "Toastty · 1 update", text: digest
                )
            ),
            ToasttySendPresentationItem(
                clientRequestID: "from-task", text: "[Toastty] From task Fix the unread dot\nChecks passed.",
                content: waitingQueue(2),
                hostMessage: .sender("task Fix the unread dot", text: "Checks passed.\n\nThe second paragraph.",
                                     timeText: "waiting")
            ),
        ], working: true, name: "coordinator-waiting-messages")
        XCTAssertFalse(waiting.texts.contains { $0.contains("[Toastty]") }, "A waiting message shows raw")
        XCTAssertFalse(waiting.texts.contains { $0.contains("The second paragraph.") },
                       "A waiting sender's message shows as its closed line")

        // A turn that the user started shows its line under the message
        // before any work comes.
        let asked = try render(
            [Self.row(11, .userMessage(text: "What blocks the release?", origin: .local))],
            working: true, name: "coordinator-user-turn-starting"
        )
        XCTAssertEqual(asked.spinners, 1)

        // A session's chat keeps its running work open, so the agent's
        // notes show as they come, and only the row at the end has a
        // spinner.
        let session = try render(
            [
                Self.row(12, .userMessage(text: "Fix the flaky upload test", origin: .local)),
                Self.row(13, .assistantMessage(text: "Checking its pull request.", phase: .commentary)),
                Self.row(14, .toolStarted(callID: "test", name: "Bash", detail: "swift test --filter Upload")),
            ],
            working: true, options: ToasttyTranscriptOptions(), name: "session-running-turn"
        )
        XCTAssertTrue(session.texts.contains { $0.contains("Checking its pull request") })
        XCTAssertEqual(session.spinners, 1, "The chip and the row both show a spinner")

        // A click on the line opens the digest and the work.
        let transcript = ToasttyTranscriptView(
            state: ToasttyConversationPresentationState(
                rows: wake + [answer], phase: .live, revision: .initial, historyTruncated: false
            ),
            isSubmitting: false,
            readAcknowledgementEpoch: .ready,
            jumpToLiveEdgeRequest: .constant(0),
            canAcknowledgeRead: false,
            options: Self.coordinatorOptions
        )
        let (hostingView, window) = Self.host(transcript, size: size)
        defer { window.close() }
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        func shownTexts() -> [String] {
            Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self).map(\.string)
        }
        let lineY = try XCTUnwrap(
            Self.firstDrawnRow(in: try Self.snapshot(hostingView), scale: window.backingScaleFactor), "Nothing is drawn"
        )
        try click(CGPoint(x: size.width / 2, y: lineY + 6), in: hostingView, window: window, size: size)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, shownTexts().contains(where: { $0.contains("Checking its pull request") }) == false {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertTrue(shownTexts().contains { $0.contains("Checking its pull request") }, "The line does not open the work")
        XCTAssertTrue(shownTexts().contains { $0.contains("[Toastty] Wake") }, "The open line does not show the digest")
        try keep(try Self.snapshot(hostingView), name: "coordinator-wake-open")
    }

    /// A message that `coordinator send` brought is one muted line: its
    /// sender, its first line and its time. A click opens the whole message
    /// under the line, as Markdown, with a block of cards as text, also in
    /// a chat that draws cards; a second click closes it. The coordinator's
    /// answer stays under the line. In a narrow chat the line stays one
    /// line, and the message's text is cut before the sender's name.
    func testASendersMessageIsOneLineThatOpensInPlace() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let body = """
        Both are on `main`.

        - **#604** merged at `1ae697d53`.
        - **#608** merged at `f777a97f2`.

        ```toastty-cards
        {"cards":[{"kind":"review","task":"8C2F1D3A-4B5C-4D6E-8F70-1A2B3C4D5E6F"}]}
        ```
        """
        let sent = CoordinatorMessageHeader.message(
            from: .task(id: UUID(), title: "Message cards 3: rows, stopped and released cards"), text: body
        )
        let message = try XCTUnwrap(CoordinatorChatTranscript.hostMessage(sent, timeText: "12:46 PM"))
        XCTAssertEqual(message.summary,
                       "From task Message cards 3: rows, stopped and released cards · Both are on main. · 12:46 PM")
        let rows = [
            Self.row(1, .hostMessage(message)),
            Self.row(2, .assistantMessage(text: "Both step 3 pull requests are merged.", phase: .final)),
        ]
        for (width, name) in [(CGFloat(560), "full"), (CGFloat(340), "narrow")] {
            let size = CGSize(width: width, height: 420)
            let transcript = ToasttyTranscriptView(
                state: ToasttyConversationPresentationState(rows: rows, phase: .live, revision: .initial, historyTruncated: false),
                isSubmitting: false,
                readAcknowledgementEpoch: .ready,
                jumpToLiveEdgeRequest: .constant(0),
                canAcknowledgeRead: false,
                options: Self.coordinatorOptions
            )
            .environment(\.toasttyDrawsMessageCards, true)
            .environment(\.toasttyDrawsOfferCards, true)
            let (hostingView, window) = Self.host(transcript, size: size)
            defer { window.close() }
            // A click reaches SwiftUI only in a window that is on screen. Off
            // the visible screen, so the real pointer never moves over it.
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.makeKeyAndOrderFront(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            let scale = hostingView.window?.backingScaleFactor ?? 2
            func shownTexts() -> [String] {
                Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self).map(\.string)
            }
            func settle() throws -> [ClosedRange<CGFloat>] {
                RunLoop.main.run(until: Date().addingTimeInterval(0.8))
                hostingView.layoutSubtreeIfNeeded()
                return Self.drawnRows(in: try Self.snapshot(hostingView), scale: scale)
            }

            let closed = try settle()
            let line = try XCTUnwrap(closed.first)
            XCTAssertLessThan(line.upperBound - line.lowerBound, 24, "The line wraps: \(closed)")
            XCTAssertTrue(shownTexts().contains { $0.contains("Both step 3 pull requests are merged.") })
            XCTAssertFalse(shownTexts().contains { $0.contains("1ae697d53") }, "A closed line shows the message")
            try keep(try Self.snapshot(hostingView), name: "coordinator-sender-line-\(name)-closed")

            try click(CGPoint(x: width / 2, y: (line.lowerBound + line.upperBound) / 2),
                      in: hostingView, window: window, size: size)
            _ = try settle()
            let open = shownTexts()
            XCTAssertTrue(open.contains { $0.contains("Both are on main.") })
            XCTAssertTrue(open.contains { $0.contains("1ae697d53") })
            XCTAssertFalse(open.contains { $0.contains("**") || $0.contains("`main`") }, "The message shows as Markdown")
            XCTAssertTrue(open.contains { $0.contains(#""cards""#) }, "A sender's block of cards stays text")
            XCTAssertTrue(open.contains { $0.contains("Both step 3 pull requests are merged.") })
            try keep(try Self.snapshot(hostingView), name: "coordinator-sender-line-\(name)-open")

            try click(CGPoint(x: width / 2, y: (line.lowerBound + line.upperBound) / 2),
                      in: hostingView, window: window, size: size)
            _ = try settle()
            XCTAssertFalse(shownTexts().contains { $0.contains("1ae697d53") }, "A second click closes the message")
        }

        // While the turn that the message started runs, its work strip
        // shows that the coordinator works: the line does not as well.
        let running = ToasttyTranscriptView(
            state: ToasttyConversationPresentationState(
                rows: [rows[0], Self.row(3, .toolStarted(callID: "read", name: "Bash", detail: "toastty task list"))],
                phase: .live, revision: .initial, historyTruncated: false
            ),
            isSubmitting: false,
            readAcknowledgementEpoch: .working,
            workingIndicator: ToasttyTranscriptWorkingIndicator(turnElapsed: .init(
                secondsAtReceipt: 16, receivedAtMonotonicTime: ProcessInfo.processInfo.systemUptime
            )),
            jumpToLiveEdgeRequest: .constant(0),
            canAcknowledgeRead: false,
            options: Self.coordinatorOptions
        )
        let (runningView, runningWindow) = Self.host(running, size: CGSize(width: 560, height: 420))
        defer { runningWindow.close() }
        try keep(try Self.snapshot(runningView), name: "coordinator-sender-line-running")
        XCTAssertEqual(Self.descendants(of: runningView, as: ToasttyLayerAnimationNSView.self).count, 1,
                       "More than one thing says that the coordinator works")
    }

    private static let coordinatorOptions = ToasttyTranscriptOptions(
        readOnlyInteractionMessage: "Answer in the terminal",
        showsMessageCopyButton: true,
        foldsRunningWork: true
    )

    private func click(_ point: CGPoint, in hostingView: NSView, window: NSWindow, size: CGSize) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: hostingView.convert(
                    CGPoint(x: point.x, y: hostingView.isFlipped ? point.y : size.height - point.y), to: nil
                ),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            ))
            window.sendEvent(event)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
    }

    /// The transcript opens at the line above the messages the reader has
    /// not seen, not at the latest response, and Jump to latest counts them.
    func testTheTranscriptOpensAtTheNewMessagesLine() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        var rows: [ToasttyTranscriptRow] = []
        for index in 1 ... 6 {
            rows.append(Self.row(UInt64(rows.count + 1), .userMessage(text: "Earlier question \(index)", origin: .local)))
            rows.append(Self.row(UInt64(rows.count + 1), .assistantMessage(
                text: "Earlier answer \(index). The coordinator checked the task and reported its state.",
                phase: .final
            )))
        }
        let digest = "[Toastty] Wake: this message is from Toastty, not from the user.\n"
            + "- [Fix the unread dot](toastty://task/2): needsYou (review) at 2026-11-14T18:52:03Z"
        let firstNew = Self.row(UInt64(rows.count + 1), .hostMessage(.init(summary: "Toastty · 1 update · 10:52 AM", text: digest)))
        rows.append(firstNew)
        rows.append(Self.row(UInt64(rows.count + 1), .assistantMessage(
            text: "Fix the unread dot is ready for your review.", phase: .final
        )))
        let longAnswer = (1 ... 24).map { "- Check \($0) of the release passed on the mini." }.joined(separator: "\n")
        rows.append(Self.row(UInt64(rows.count + 1), .assistantMessage(text: "The release checks:\n\n" + longAnswer, phase: .final)))
        let state = ToasttyConversationPresentationState(rows: rows, phase: .live, revision: .initial, historyTruncated: false)

        let size = CGSize(width: 560, height: 520)
        let transcript = ToasttyTranscriptView(
            state: state,
            isSubmitting: false,
            readAcknowledgementEpoch: .ready,
            jumpToLiveEdgeRequest: .constant(0),
            canAcknowledgeRead: false,
            newMessages: ToasttyNewMessagesMarker(firstRowID: firstNew.id, count: 2)
        )
        let (hostingView, window) = Self.host(transcript, size: size)
        defer { window.close() }
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        hostingView.layoutSubtreeIfNeeded()

        func top(of fragment: String) throws -> CGFloat {
            let view = try XCTUnwrap(
                Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self).first { $0.string.contains(fragment) },
                "No rendered text view contains \"\(fragment)\""
            )
            let frame = view.convert(view.bounds, to: hostingView)
            return hostingView.isFlipped ? frame.minY : size.height - frame.maxY
        }
        // The line is at the top, then the wake's line, then the first
        // unseen response; the messages before them are above the view.
        // Opened at the latest response instead, the first unseen response
        // would be at the top with the two lines above the view.
        let firstNewTop = try top(of: "ready for your review")
        XCTAssertGreaterThan(firstNewTop, 50, "The new messages' line or the wake's line is above the view")
        XCTAssertLessThan(firstNewTop, 140, "The transcript did not open at the new messages' line")
        XCTAssertLessThan(try top(of: "Earlier answer 6"), 0, "The read messages fill the view")
        try keep(try Self.snapshot(hostingView), name: "coordinator-new-messages-line")
    }

    // MARK: - The answer that the agent writes

    /// The answer that the agent writes (`ToasttyLiveMessage`) stands where
    /// its row will stand, with the same size, so nothing moves when the
    /// row takes its place: in a turn without work and after a turn's
    /// folded work. While it shows, it is the one place that shows that
    /// the agent works, in the room of the answer's buttons.
    func testTheLiveAnswerStandsWhereItsRowWillStand() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let answer = [
            "The release is ready.",
            "- The macOS suite passed on the Mac mini.\n- The release notes are drafted.",
            "Say **ship it** and I start the release task.",
        ].joined(separator: "\n\n")
        var earlier: [ToasttyTranscriptRow] = []
        for index in 1 ... 5 {
            earlier.append(Self.row(UInt64(earlier.count + 1), .userMessage(text: "Earlier question \(index)", origin: .local)))
            earlier.append(Self.row(UInt64(earlier.count + 1), .assistantMessage(
                text: "Earlier answer \(index). The coordinator checked the task and reported its state.", phase: .final
            )))
        }
        let question = Self.row(20, .userMessage(text: "Is the release ready?", origin: .local))
        let work = [
            Self.row(21, .assistantMessage(text: "I check the release task.", phase: .commentary)),
            Self.row(22, .toolStarted(callID: "release", name: "Bash", detail: "toastty task get")),
            Self.row(23, .toolFinished(callID: "release", name: "Bash", outcome: .succeeded, detail: nil)),
        ]
        let answerRow = Self.row(30, .assistantMessage(text: answer, phase: .final))
        let size = CGSize(width: 560, height: 520)

        struct Shown {
            var answerFrame: CGRect
            var spinnerFrames: [CGRect]
        }
        func show(_ rows: [ToasttyTranscriptRow], live: String?, working: Bool, name: String) throws -> Shown {
            let message = ToasttyLiveMessage()
            if let live { message.show(partialText: live) }
            let transcript = ToasttyTranscriptView(
                state: ToasttyConversationPresentationState(
                    rows: rows, phase: .live, revision: .initial, historyTruncated: false
                ),
                isSubmitting: false,
                readAcknowledgementEpoch: working ? .working : .ready,
                workingIndicator: working ? ToasttyTranscriptWorkingIndicator(turnElapsed: .init(
                    secondsAtReceipt: 16, receivedAtMonotonicTime: ProcessInfo.processInfo.systemUptime
                )) : nil,
                jumpToLiveEdgeRequest: .constant(0),
                canAcknowledgeRead: false,
                options: Self.coordinatorOptions,
                replyToMessage: { _ in },
                liveMessage: live == nil ? nil : message
            )
            let (hostingView, window) = Self.host(transcript, size: size)
            defer { window.close() }
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderFront(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.8))
            hostingView.layoutSubtreeIfNeeded()
            try keep(try Self.snapshot(hostingView), name: name)
            func frame(_ view: NSView) -> CGRect {
                let frame = view.convert(view.bounds, to: hostingView)
                return hostingView.isFlipped ? frame : CGRect(
                    x: frame.minX, y: size.height - frame.maxY, width: frame.width, height: frame.height
                )
            }
            let text = try XCTUnwrap(
                Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self)
                    .first { $0.string.contains("The release is ready") },
                "The answer's text is not drawn in \(name)"
            )
            return Shown(
                answerFrame: frame(text),
                spinnerFrames: Self.descendants(of: hostingView, as: ToasttyLayerAnimationNSView.self).map(frame)
            )
        }

        for (name, turn) in [("plain", earlier + [question]), ("after-work", earlier + [question] + work)] {
            // Half of the answer, then all of it, then its row.
            let half = try show(turn, live: String(answer.prefix(70)), working: true, name: "live-answer-\(name)-1-half")
            let whole = try show(turn, live: answer, working: true, name: "live-answer-\(name)-2-whole")
            let row = try show(turn + [answerRow], live: nil, working: false, name: "live-answer-\(name)-3-row")

            XCTAssertEqual(whole.answerFrame.minY, row.answerFrame.minY, accuracy: 0.5, "\(name): the answer moves when its row comes")
            XCTAssertEqual(whole.answerFrame.height, row.answerFrame.height, accuracy: 0.5, "\(name): the answer's size changes")
            XCTAssertEqual(whole.answerFrame.minX, row.answerFrame.minX, accuracy: 0.5)
            // One spinner, under the text: the turn's own line shows none.
            for live in [half, whole] {
                XCTAssertEqual(live.spinnerFrames.count, 1, "\(name): \(live.spinnerFrames)")
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(live.spinnerFrames.first).minY, live.answerFrame.maxY)
                // The working line stands inside the room of the buttons:
                // the chat's end is the same with it and with the row.
                XCTAssertLessThan(try XCTUnwrap(live.spinnerFrames.first).maxY, size.height)
            }
            XCTAssertEqual(row.spinnerFrames.count, 0)
        }
    }

    /// The answer of a quiet wake turn is part of the turn's folded work.
    /// While the agent writes it, it shows only where its row will show:
    /// nowhere while the turn's line is closed, and the line goes on
    /// showing that the agent works.
    func testTheLiveAnswerOfAQuietWakeTurnStaysFolded() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let header = "[Toastty] Wake: this message is from Toastty, not from the user."
        let turn = [
            Self.row(1, .assistantMessage(text: "The release task runs.", phase: .final)),
            Self.row(2, .hostMessage(.init(summary: "Toastty · 1 update · 1:52 PM", title: "Toastty · 1 update",
                                           text: header, foldsTurn: true))),
            Self.row(3, .toolStarted(callID: "quiet", name: "Bash", detail: "toastty coordinator wake --clear --quiet")),
            Self.row(4, .toolFinished(callID: "quiet", name: "Bash", outcome: .succeeded, detail: nil)),
        ]
        let message = ToasttyLiveMessage()
        message.show(partialText: "Nothing needs you.")
        let size = CGSize(width: 560, height: 300)
        let transcript = ToasttyTranscriptView(
            state: ToasttyConversationPresentationState(rows: turn, phase: .live, revision: .initial, historyTruncated: false),
            isSubmitting: false,
            readAcknowledgementEpoch: .working,
            workingIndicator: ToasttyTranscriptWorkingIndicator(turnElapsed: .init(
                secondsAtReceipt: 4, receivedAtMonotonicTime: ProcessInfo.processInfo.systemUptime
            )),
            jumpToLiveEdgeRequest: .constant(0),
            canAcknowledgeRead: false,
            options: Self.coordinatorOptions,
            liveMessage: message
        )
        let (hostingView, window) = Self.host(transcript, size: size)
        defer { window.close() }
        let texts = Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self).map(\.string)
        XCTAssertTrue(texts.contains { $0.contains("The release task runs") })
        XCTAssertFalse(texts.contains { $0.contains("Nothing needs you") }, "The quiet turn shows its answer while it is written")
        // The digest's line shows the work; no working row is at the end.
        XCTAssertEqual(Self.descendants(of: hostingView, as: ToasttyLayerAnimationNSView.self).count, 1)
        try keep(try Self.snapshot(hostingView), name: "live-answer-quiet-turn")
    }

    /// What a piece of the agent's answer costs the main thread, in a chat
    /// of 60 turns. Only the live row observes the text, so a piece draws
    /// that row. The other way to show the text, as a row of the
    /// transcript's state, makes the transcript work through every row for
    /// each piece; the test runs both and keeps the numbers.
    func testAPieceOfTheLiveAnswerDrawsItsRowAndNotTheTranscript() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        var rows: [ToasttyTranscriptRow] = []
        for index in 1 ... 60 {
            rows.append(Self.row(UInt64(rows.count + 1), .userMessage(text: "Question \(index) about the release", origin: .local)))
            rows.append(Self.row(UInt64(rows.count + 1), .assistantMessage(
                text: "Answer \(index). The **macOS suite** passed on the Mac mini.\n\n"
                    + "- The release notes are drafted.\n- The pull request `#\(400 + index)` is ready.\n\n"
                    + "Say *ship it* and I start the release task.",
                phase: .final
            )))
        }
        rows.append(Self.row(UInt64(rows.count + 1), .userMessage(text: "Tell me a long story", origin: .local)))
        // Each piece of the first kind adds a line. Claude's pieces at the
        // chat model's pace are smaller: a few words, a new line with each
        // fourth piece or so.
        let lines = (1 ... 60).map { "Piece \($0) of the story has about a dozen words in it, more or less. " }
        let words = (1 ... 60).map { "and piece \($0) more, " }
        let size = CGSize(width: 560, height: 700)
        let working = ToasttyTranscriptWorkingIndicator(turnElapsed: .init(
            secondsAtReceipt: 5, receivedAtMonotonicTime: ProcessInfo.processInfo.systemUptime
        ))

        struct Cost {
            var transcriptBodies: Int
            var mainThreadMilliseconds: Double
            /// The cost of each 15 pieces: the text is longer in each.
            var quarters: [Double]
            var lastLineIsOnScreen: Bool
        }
        /// Shows each piece through `showPiece` and gives the cost of all.
        func measure<Content: View>(
            _ content: Content, pieces: [String] = lines, showPiece: (String) -> Void
        ) throws -> Cost {
            let (hostingView, window) = Self.host(content, size: size)
            defer { window.close() }
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderFront(nil)
            var text = "The story starts here. "
            showPiece(text)
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            let bodies = ToasttyTranscriptBodyCount.value
            let cpu = Self.threadCPUSeconds()
            var quarters: [Double] = []
            var quarterStart = cpu
            for (index, piece) in pieces.enumerated() {
                text += piece
                showPiece(text)
                // The chat model's shortest time between two draws.
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                if index % 15 == 14 {
                    let now = Self.threadCPUSeconds()
                    quarters.append((now - quarterStart) * 1_000 / 15)
                    quarterStart = now
                }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            let cost = (Self.threadCPUSeconds() - cpu) * 1_000
            hostingView.layoutSubtreeIfNeeded()
            // A long answer draws as several blocks, one text view each,
            // and a block can end inside a piece. The lowest view has the
            // answer's end.
            func bottom(_ view: NSView) -> CGFloat {
                let frame = view.convert(view.bounds, to: hostingView)
                return hostingView.isFlipped ? frame.maxY : size.height - frame.minY
            }
            let answerViews = Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self)
                // Each piece has "iece" or "more", and no other row has.
                .filter { $0.string.contains("iece") || $0.string.contains("more") }
                .sorted { bottom($0) < bottom($1) }
            let lastWords = String(pieces[59].trimmingCharacters(in: .whitespaces).suffix(12))
            XCTAssertTrue(answerViews.map(\.string).joined().contains(lastWords), "The last piece is not drawn")
            // The transcript follows its end while the text grows.
            let end = bottom(try XCTUnwrap(answerViews.last, "The answer is not drawn"))
            return Cost(
                transcriptBodies: ToasttyTranscriptBodyCount.value - bodies,
                mainThreadMilliseconds: cost,
                quarters: quarters,
                lastLineIsOnScreen: end <= size.height && end > size.height - 80
            )
        }

        let state = ToasttyConversationPresentationState(rows: rows, phase: .live, revision: .initial, historyTruncated: false)
        let message = ToasttyLiveMessage()
        let live = try measure(ToasttyTranscriptView(
            state: state, isSubmitting: false, readAcknowledgementEpoch: .working, workingIndicator: working,
            jumpToLiveEdgeRequest: .constant(0), canAcknowledgeRead: false, options: Self.coordinatorOptions,
            liveMessage: message
        )) { message.show(partialText: $0) }

        // The same answer in a chat of one turn: the cost of the live row
        // without a long chat around it.
        let shortMessage = ToasttyLiveMessage()
        let shortChat = try measure(ToasttyTranscriptView(
            state: ToasttyConversationPresentationState(
                rows: Array(rows.suffix(1)), phase: .live, revision: .initial, historyTruncated: false
            ),
            isSubmitting: false, readAcknowledgementEpoch: .working, workingIndicator: working,
            jumpToLiveEdgeRequest: .constant(0), canAcknowledgeRead: false, options: Self.coordinatorOptions,
            liveMessage: shortMessage
        )) { shortMessage.show(partialText: $0) }

        let wordsMessage = ToasttyLiveMessage()
        let liveWords = try measure(ToasttyTranscriptView(
            state: state, isSubmitting: false, readAcknowledgementEpoch: .working, workingIndicator: working,
            jumpToLiveEdgeRequest: .constant(0), canAcknowledgeRead: false, options: Self.coordinatorOptions,
            liveMessage: wordsMessage
        ), pieces: words) { wordsMessage.show(partialText: $0) }

        let holder = TranscriptStateHolder(state: state)
        let asRow = try measure(TranscriptStateHost(holder: holder, working: working, options: Self.coordinatorOptions)) { text in
            holder.state = ToasttyConversationPresentationState(
                rows: rows + [Self.row(10_000, .assistantMessage(text: text, phase: .final))],
                phase: .live, revision: .appended, historyTruncated: false
            )
        }

        func line(_ name: String, _ cost: Cost) -> String {
            let quarters = cost.quarters.map { String(format: "%.1f", $0) }.joined(separator: " / ")
            return "\(name): \(String(format: "%.1f", cost.mainThreadMilliseconds / 60)) ms of the main thread for each piece "
                + "(\(quarters) ms in the four quarters, as the text grows), "
                + "\(cost.transcriptBodies) runs of the transcript's body"
        }
        let report = """
        60 pieces of an answer, one draw for each piece, one piece each 100 ms. A piece is a line (the answer grows \
        to 4 KB, and each draw adds a line), or a few words (1.3 KB, a new line with each fourth draw).
        \(line("live row, lines, chat of 60 turns (\(rows.count) rows)", live))
        \(line("live row, words, chat of 60 turns", liveWords))
        \(line("live row, lines, chat of one turn", shortChat))
        \(line("row of the transcript's state, lines, chat of 60 turns", asRow))
        """
        print("LIVE-ANSWER-COST\n\(report)")
        let attachment = XCTAttachment(string: report)
        attachment.name = "live-answer-cost"
        attachment.lifetime = .keepAlways
        add(attachment)
        try Self.writeEvidence(Data(report.utf8), name: "live-answer-cost", fileExtension: "txt")

        XCTAssertTrue(live.lastLineIsOnScreen, "The transcript does not follow the growing answer")
        XCTAssertLessThan(live.mainThreadMilliseconds, asRow.mainThreadMilliseconds)
        // The pieces added about 50 lines. The transcript's body may run
        // for a change of its own state, not for each piece or each line.
        XCTAssertLessThan(live.transcriptBodies, 10, "The transcript's body runs while the answer grows")
        XCTAssertLessThan(liveWords.transcriptBodies, 10, "The transcript's body runs while the answer grows")
        XCTAssertTrue(liveWords.lastLineIsOnScreen, "The transcript does not follow the growing answer")
        XCTAssertGreaterThanOrEqual(asRow.transcriptBodies, 60)
    }

    private static func threadCPUSeconds() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
    }

    /// The top of the first pixel row, in points, that differs from the
    /// top-left pixel's color.
    private static func firstDrawnRow(in bitmap: NSBitmapImageRep, scale: CGFloat) -> CGFloat? {
        drawnRows(in: bitmap, scale: scale).first?.lowerBound
    }

    /// The bands of drawn pixel rows, top first, in points: each line or
    /// card of the transcript, with background between them.
    private static func drawnRows(in bitmap: NSBitmapImageRep, scale: CGFloat) -> [ClosedRange<CGFloat>] {
        guard let background = bitmap.colorAt(x: 0, y: 0) else { return [] }
        func isDrawn(_ y: Int) -> Bool {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                let difference = abs(color.redComponent - background.redComponent)
                    + abs(color.greenComponent - background.greenComponent)
                    + abs(color.blueComponent - background.blueComponent)
                if difference > 0.08 { return true }
            }
            return false
        }
        var bands: [ClosedRange<CGFloat>] = []
        var start: Int?
        for y in 0 ..< bitmap.pixelsHigh {
            if isDrawn(y) {
                if start == nil { start = y }
            } else if let first = start {
                bands.append(CGFloat(first) / scale ... CGFloat(y - 1) / scale)
                start = nil
            }
        }
        if let first = start {
            bands.append(CGFloat(first) / scale ... CGFloat(bitmap.pixelsHigh - 1) / scale)
        }
        return bands
    }

    /// A response's paragraphs, list items and quote share one text view, so
    /// one drag selects across them and Copy gives plain text. The code block
    /// keeps its own view.
    func testDragSelectsAcrossTheTextBlocksOfOneResponse() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("The shared transcript uses scroll APIs from macOS 15.")
        }
        let transcript = ToasttyTranscriptView(
            state: Self.fixtureState,
            isSubmitting: false,
            readAcknowledgementEpoch: .working,
            jumpToLiveEdgeRequest: .constant(0),
            canAcknowledgeRead: false
        )
        let (hostingView, window) = Self.host(transcript, size: Self.transcriptSize)
        defer { window.close() }

        let textViews = Self.descendants(of: hostingView, as: ToasttyTranscriptTextView.self)
        let response = try XCTUnwrap(textViews.first { $0.string.contains("both Tuist graphs") })
        for fragment in ["Plan", "Move the transcript", "Add an AppKit text view", "The composer stays"] {
            XCTAssertTrue(response.string.contains(fragment), "\(fragment) is not in the response's text view")
        }
        XCTAssertFalse(response.string.contains("tuist generate"), "The code block keeps its own view")

        // Press inside the first paragraph and release after the quote's last
        // word: AppKit's own drag tracking reads the queued events.
        let start = try Self.windowPoint(of: "renderer moves", in: response, edge: .leading)
        let end = try Self.windowPoint(of: "iPhone app.", in: response, edge: .trailing)
        func mouse(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1
            ))
        }
        let middle = NSPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        NSApp.postEvent(try mouse(.leftMouseDragged, at: middle), atStart: false)
        NSApp.postEvent(try mouse(.leftMouseDragged, at: end), atStart: false)
        NSApp.postEvent(try mouse(.leftMouseUp, at: end), atStart: false)
        // The press goes to the text view itself: making the window key
        // would activate the test host and take focus from the user's app.
        XCTAssertTrue(window.contentView?.hitTest(start) === response, "The press must land on the response")
        response.mouseDown(with: try mouse(.leftMouseDown, at: start))

        // Copy's own path, on a private pasteboard so the test leaves the
        // user's clipboard alone.
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("toastty-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(response.writeSelection(to: pasteboard, types: [.string]))
        XCTAssertEqual(pasteboard.string(forType: .string), """
        renderer moves into a module that both Tuist graphs build, so the iPhone app and the Mac \
        draw a conversation with the same views. See the automation notes and ios/Project.swift.

        1. Move the transcript, turn, and tool views.
        2. Add an AppKit text view for selectable text.

        The composer stays in the iPhone app.
        """)

        try keep(try Self.snapshot(hostingView), name: "conversation-ui-macos-drag-selection")
    }

    private enum TextEdge { case leading, trailing }

    /// A point in window coordinates at one edge of the first match of `fragment`.
    private static func windowPoint(of fragment: String, in textView: NSTextView, edge: TextEdge) throws -> NSPoint {
        let range = (textView.string as NSString).range(of: fragment)
        XCTAssertNotEqual(range.location, NSNotFound, "No \"\(fragment)\" in the text view")
        let layoutManager = try XCTUnwrap(textView.layoutManager)
        let container = try XCTUnwrap(textView.textContainer)
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let edgeGlyph = edge == .leading ? glyphs.location : NSMaxRange(glyphs) - 1
        var rect = layoutManager.boundingRect(forGlyphRange: NSRange(location: edgeGlyph, length: 1), in: container)
        rect = rect.offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
        let x = edge == .leading ? rect.minX + 1 : rect.maxX + 1
        return textView.convert(NSPoint(x: x, y: rect.midY), to: nil)
    }

    /// Writes the PNG when the runner sets `TOASTTY_CONVERSATION_EVIDENCE_DIR`
    /// (pass it as `TEST_RUNNER_…` to xcodebuild).
    private static func writeEvidence(_ data: Data, name: String, fileExtension: String = "png") throws {
        guard let directory = ProcessInfo.processInfo.environment["TOASTTY_CONVERSATION_EVIDENCE_DIR"],
              directory.isEmpty == false else { return }
        let directoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        try data.write(to: directoryURL.appendingPathComponent("\(name).\(fileExtension)"))
    }

    private static func descendants<T: NSView>(of view: NSView, as type: T.Type) -> [T] {
        view.subviews.flatMap { subview in
            ((subview as? T).map { [$0] } ?? []) + descendants(of: subview, as: type)
        }
    }

    private static func sampledColorCount(in bitmap: NSBitmapImageRep) -> Int {
        var colors = Set<String>()
        for x in stride(from: 0, to: bitmap.pixelsWide, by: 7) {
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 7) {
                guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                colors.insert(String(
                    format: "%.2f-%.2f-%.2f",
                    color.redComponent, color.greenComponent, color.blueComponent
                ))
            }
        }
        return colors.count
    }

    // MARK: - Fixture

    private static let projectionRunID = UUID()
    private static let conversationID = UUID()

    private static func row(
        _ sequence: UInt64,
        _ content: ToasttyTranscriptRow.Content,
        at timestamp: Date = Date(),
        generation: UInt64 = 1
    ) -> ToasttyTranscriptRow {
        ToasttyTranscriptRow(
            id: ToasttyTranscriptRowID(
                projectionRunID: projectionRunID,
                projectionGeneration: generation,
                conversationID: conversationID,
                sequence: sequence
            ),
            timestamp: timestamp,
            provider: .claude,
            content: content
        )
    }

    private static let decisionQuestion = RemoteInteractionQuestion(
        id: "base",
        header: "Base branch",
        question: "Which branch does the pull request go into?",
        options: [
            .init(id: "coordinator", label: "feat/task-system-coordinator", detail: "The coordinator sequence"),
            .init(id: "main", label: "main"),
        ]
    )

    private static let question = RemotePendingInteraction(
        id: .init(rawValue: "fixture-question"),
        kind: .question,
        prompt: decisionQuestion.question,
        inputEpoch: RemoteInputEpoch(bindingID: UUID(), counter: 1),
        presentedAt: Date(),
        questions: [decisionQuestion],
        responseID: "fixture-response"
    )

    private static let questionAnswerState: ToasttyInteractionAnswerState = {
        var state = ToasttyInteractionAnswerState(
            key: ToasttyInteractionAnswerKey(
                interactionID: question.id,
                responseID: "fixture-response",
                inputEpoch: question.inputEpoch
            ),
            questions: [decisionQuestion]
        )
        state.apply(.toggleOption(questionID: decisionQuestion.id, optionID: "coordinator"))
        return state
    }()

    private static let response = """
    ## Plan

    The renderer moves into a module that **both Tuist graphs** build, so the \
    iPhone app and the Mac draw a conversation with the same views. See \
    [the automation notes](https://example.com/automation) and `ios/Project.swift`.

    1. Move the transcript, turn, and tool views.
    2. Add an AppKit text view for *selectable* text.

    > The composer stays in the iPhone app.

    ```bash
    sv exec -- tuist generate --no-open
    ```

    | Piece | iPhone | Mac |
    | :--- | :---: | ---: |
    | Selectable text | UITextView | NSTextView |
    | Haptics | yes | no |
    """

    private static let fixtureState = ToasttyConversationPresentationState(
        rows: [
            row(1, .userMessage(text: "Share the conversation renderer with the Mac.", origin: .local)),
            row(2, .assistantMessage(text: "I will read the iPhone views first.", phase: .commentary)),
            row(3, .toolStarted(callID: "read", name: "Read", detail: "ios/Sources/ToasttyMobileApp/Conversation")),
            row(4, .toolFinished(callID: "read", name: "Read", outcome: .succeeded, detail: nil)),
            row(5, .toolFinished(callID: "build", name: "Bash", outcome: .failed, detail: "exit 65")),
            row(6, .assistantMessage(text: response, phase: .final)),
            row(7, .userMessage(text: "Open the pull request.", origin: .remote, deliveryMode: .queue)),
            row(8, .toolStarted(callID: "push", name: "Bash", detail: "git push")),
            row(9, .subagentSummary(name: "reviewer", phase: .started, detail: "Checks the diff")),
            row(10, .interaction(ToasttyInteractionPresentation(interaction: question))),
        ],
        sendItems: [
            ToasttySendPresentationItem(
                clientRequestID: "fixture-optimistic",
                text: "Use the draft state until checks pass.",
                content: .optimistic(response: .accepted)
            ),
            ToasttySendPresentationItem(
                clientRequestID: "fixture-queued",
                text: "Then report to the parent task.",
                content: .queued(ToasttyQueuedSendPresentation(
                    position: 1, attachmentCount: 1, isPaused: false, canSteer: true
                ))
            ),
            ToasttySendPresentationItem(
                clientRequestID: "fixture-receipt",
                text: "Merge it.",
                content: .receipt(ToasttySendReceiptPresentation(kind: .rejected(.promptNotOpen)))
            ),
        ],
        phase: .live,
        revision: .initial,
        historyTruncated: true,
        hasOlder: true
    )
}

/// Holds a transcript's state for a test that changes it while the
/// transcript shows.
@MainActor
private final class TranscriptStateHolder: ObservableObject {
    @Published var state: ToasttyConversationPresentationState

    init(state: ToasttyConversationPresentationState) {
        self.state = state
    }
}

@available(macOS 15.0, *)
private struct TranscriptStateHost: View {
    @ObservedObject var holder: TranscriptStateHolder
    let working: ToasttyTranscriptWorkingIndicator
    let options: ToasttyTranscriptOptions

    var body: some View {
        ToasttyTranscriptView(
            state: holder.state, isSubmitting: false, readAcknowledgementEpoch: .working, workingIndicator: working,
            jumpToLiveEdgeRequest: .constant(0), canAcknowledgeRead: false, options: options
        )
    }
}
