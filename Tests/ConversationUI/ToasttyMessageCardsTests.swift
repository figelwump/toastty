@testable import ConversationUI
import Foundation
import RemoteProtocol
import XCTest

/// The coordinator's cards in the shared chat views: which block of a
/// message is a group of cards, and what each card shows from its task's
/// record. Both test targets compile this file.
///
/// Failure modes covered: a block of cards cut into pieces as code is; a
/// broken block or another language's block drawn as cards; a Merge drawn
/// while the task's Merge control does not offer the merge with one click
/// (a blocker, a merge under way, a closed pull request, a device that may
/// not act); a Complete Task drawn for a task that its control does not
/// let complete; the message's buttons in a card that does not end the
/// message; a card that stays open after its pull request merged or its
/// task finished; a card for a task that the host does not know, for a
/// watched task space, or of an unknown kind, drawn with buttons; the
/// checks said twice; the tasks of cards in a user's message counted; a
/// card's labeled lines folded after the first line.
@MainActor
final class ToasttyMessageCardsTests: XCTestCase {
    private static let taskID = UUID(uuidString: "DB714709-3A70-4557-9319-0A10D54A7FC6")!
    private static let pullRequestURL = URL(string: "https://github.com/example/toastty/pull/506")!

    private static func message(_ json: String, language: String = CoordinatorMessageCardGroup.codeLanguage) -> String {
        "[Fix the dot](toastty://task/\(taskID.uuidString)) is ready for your review.\n\n```\(language)\n\(json)\n```"
    }

    private static let cardJSON = #"{"cards": [{"id": "review-506", "task": "DB714709-3A70-4557-9319-0A10D54A7FC6", "kind": "review", "text": "It changes the dot.\n\nNot covered: the iPhone."}]}"#

    private static func cardGroups(in blocks: [ToasttyMarkdownBlock]) -> [CoordinatorMessageCardGroup] {
        blocks.compactMap { block in
            if case .cards(let group) = block.style { return group }
            return nil
        }
    }

    private static let merge = RemoteTaskActionItem(action: .merge, title: "Merge PR #506")
    private static let archive = RemoteTaskActionItem(action: .archive, title: "Archive Task…")

    private static func task(
        group: RemoteTaskGroup = .needsYou,
        hasRecord: Bool = true,
        pullRequest: RemoteTaskPullRequest? = RemoteTaskPullRequest(number: 506, url: pullRequestURL, state: .open, checks: .passing),
        mergeControl: RemoteTaskMergeControl? = RemoteTaskMergeControl(
            kind: .merge, title: "Merge PR #506", action: merge, menu: [archive]
        )
    ) -> RemoteTaskSummary {
        RemoteTaskSummary(
            id: taskID, hasRecord: hasRecord, title: "Fix the dot", group: group, mark: .review,
            statusLine: "Ready for review", stageTitle: "Needs you", stageReason: "a pull request waits for review",
            pullRequest: pullRequest, activityAt: Date(timeIntervalSince1970: 0), mergeControl: mergeControl
        )
    }

    private static let card = CoordinatorMessageCard(id: "review-506", taskID: taskID, kindName: "review", text: "It changes the dot.")

    private static func presentation(
        _ task: RemoteTaskSummary?, card: CoordinatorMessageCard = card, canAct: Bool = true
    ) -> ToasttyMessageCardPresentation {
        .make(card, task: task, canActOnTasks: canAct)
    }

    // MARK: - The block

    func testABlockOfCardsIsOneGroupAndOtherBlocksStayCode() {
        let blocks = ToasttyMarkdownParser.parse(Self.message(Self.cardJSON))
        XCTAssertEqual(Self.cardGroups(in: blocks).map { $0.cards.map(\.id) }, [["review-506"]])
        // The text before the block stays text.
        XCTAssertEqual(blocks.count, 2)

        for text in [
            Self.message(#"{"cards": ["#),
            Self.message(#"{"cards": [{"id": "a", "task": "not-a-task", "kind": "review"}]}"#),
            Self.message(Self.cardJSON, language: "json"),
            Self.message(Self.cardJSON, language: CoordinatorOfferGroup.codeLanguage),
        ] {
            let blocks = ToasttyMarkdownParser.parse(text)
            XCTAssertTrue(Self.cardGroups(in: blocks).isEmpty, text)
            XCTAssertTrue(blocks.contains { block in
                if case .code = block.style { return true }
                return false
            }, text)
        }
    }

    /// A long message draws as several rows. The cards stay one block, in
    /// a row of their own.
    func testALongBlockOfCardsIsNotCutIntoPieces() throws {
        let cards = (1...8).map { index in
            #"{"id": "review-\#(index)", "task": "\#(UUID().uuidString)", "kind": "review", "text": "\#(String(repeating: "A note on the change. ", count: 30))"}"#
        }
        let text = String(repeating: "A paragraph before the cards. ", count: 60)
            + "\n\n" + Self.message("[" + cards.joined(separator: ",\n") + "]")
        XCTAssertGreaterThan(text.count, ToasttyMarkdownChunking.chunkThreshold * 2)
        let chunks = ToasttyMarkdownChunking.split(text)
        XCTAssertGreaterThan(chunks.count, 1)
        let groups = chunks.flatMap { Self.cardGroups(in: $0.blocks) }
        XCTAssertEqual(groups.map(\.cards.count), [8])
        let cardsChunk = try XCTUnwrap(chunks.first { Self.cardGroups(in: $0.blocks).isEmpty == false })
        XCTAssertEqual(cardsChunk.blocks.count, 1)
    }

    /// The host reads only the tasks that the agent's cards name.
    func testTheTasksOfTheCardsAreThoseOfTheAgentsMessages() {
        let conversationID = RemoteConversationID(rawValue: UUID())
        func event(_ sequence: UInt64, _ payload: ConversationEventPayload) -> ConversationEvent {
            ConversationEvent(
                conversationID: conversationID, sequence: sequence, eventID: "event-\(sequence)",
                timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(sequence)), provider: .claude, payload: payload
            )
        }
        let quotedTaskID = UUID()
        let quoted = #"{"cards": [{"id": "x", "task": "\#(quotedTaskID.uuidString)", "kind": "review"}]}"#
        let events = [
            event(1, .userMessage(.init(text: Self.message(quoted), origin: .local))),
            event(2, .assistantMessage(.init(text: Self.message(Self.cardJSON), phase: .final))),
            event(3, .assistantMessage(.init(text: Self.message("not json"), phase: .final))),
        ]
        XCTAssertEqual(ToasttyMessageCards.taskIDs(in: events), [Self.taskID])
    }

    /// The message's accessibility label names the cards, which have their
    /// own labels, and leaves out their data.
    func testTheSpokenMessageNamesTheCards() {
        let spoken = ToasttyOfferGroupView.spokenText(of: Self.message(Self.cardJSON))
        XCTAssertTrue(spoken.hasSuffix("1 card"), spoken)
        XCTAssertFalse(spoken.contains("review-506"), spoken)
    }

    /// Reply on a card quotes the whole message, and the reply's strip
    /// shows the words before the block, not its data.
    func testTheQuoteOfACardsMessageIsItsTextBeforeTheBlock() {
        XCTAssertEqual(ToasttyMessageQuote.excerpt(of: Self.message(Self.cardJSON)), "Fix the dot is ready for your review.")
        // A message that starts with its block keeps the old excerpt.
        let blockFirst = "```toastty-cards\n\(Self.cardJSON)\n```"
        XCTAssertTrue(ToasttyMessageQuote.excerpt(of: blockFirst).contains("review-506"))
    }

    // MARK: - A review that waits

    func testAReviewOffersTheMergeOfTheTasksMergeControl() throws {
        guard case .review(let review) = Self.presentation(Self.task()) else { return XCTFail("not a review") }
        XCTAssertEqual(review.action, Self.merge)
        XCTAssertEqual(review.pullRequest?.number, 506)
        XCTAssertEqual(review.checks, .passing)
        XCTAssertNil(review.status)

        // A device that may not act on tasks draws no Merge.
        guard case .review(let readOnly) = Self.presentation(Self.task(), canAct: false) else { return XCTFail("not a review") }
        XCTAssertNil(readOnly.action)
    }

    func testAReviewDrawsNoMergeThatTheMergeControlDoesNotOfferWithOneClick() throws {
        // GitHub reports a blocker: the top bar opens the pull request, and
        // its menu merges. The card says why and offers no Merge.
        let blocked = Self.task(
            pullRequest: RemoteTaskPullRequest(number: 506, url: Self.pullRequestURL, state: .open, checks: .failing),
            mergeControl: RemoteTaskMergeControl(
                kind: .openPullRequest, title: "Open PR #506", detail: "Checks failing", menu: [Self.merge, Self.archive]
            )
        )
        guard case .review(let review) = Self.presentation(blocked) else { return XCTFail("not a review") }
        XCTAssertNil(review.action)
        XCTAssertEqual(review.status, "Checks failing")
        // The status says the checks: no second mark.
        XCTAssertNil(review.checks)

        // A blocker that is not the checks keeps the checks' mark, also
        // while they run.
        for checks in [RemoteTaskPullRequestChecks.passing, .running] {
            let reviewRequired = Self.task(
                pullRequest: RemoteTaskPullRequest(number: 506, url: Self.pullRequestURL, state: .open, checks: checks),
                mergeControl: RemoteTaskMergeControl(
                    kind: .openPullRequest, title: "Open PR #506", detail: "Review required", menu: [Self.merge]
                )
            )
            guard case .review(let waiting) = Self.presentation(reviewRequired) else { return XCTFail("not a review") }
            XCTAssertEqual(waiting.status, "Review required")
            XCTAssertEqual(waiting.checks, checks)
        }

        let merging = Self.task(mergeControl: RemoteTaskMergeControl(kind: .merging, title: "Merging PR #506…"))
        guard case .review(let underWay) = Self.presentation(merging) else { return XCTFail("not a review") }
        XCTAssertNil(underWay.action)
        XCTAssertEqual(underWay.status, "Merging PR #506…")

        // A merge control whose tap is not a merge, such as a task space
        // closed and opened again with another control.
        let archiveOnly = Self.task(mergeControl: RemoteTaskMergeControl(kind: .merge, title: "Merge PR #506", action: Self.archive))
        guard case .review(let other) = Self.presentation(archiveOnly) else { return XCTFail("not a review") }
        XCTAssertNil(other.action)

        // No task space open: the task has no Merge control.
        guard case .review(let closedSpace) = Self.presentation(Self.task(mergeControl: nil)) else { return XCTFail("not a review") }
        XCTAssertNil(closedSpace.action)
        XCTAssertEqual(closedSpace.pullRequest?.number, 506)

        // A pull request closed without a merge.
        let closed = Self.task(pullRequest: RemoteTaskPullRequest(number: 506, url: Self.pullRequestURL, state: .closed, checks: .passing))
        guard case .review(let closedPR) = Self.presentation(closed) else { return XCTFail("not a review") }
        XCTAssertNil(closedPR.action)
        XCTAssertEqual(closedPR.status, "Closed")
        XCTAssertNil(closedPR.checks)
    }

    /// The host's click runs the same rule as the card's drawing.
    func testTheMainActionRuleIsTheCardsForTheHostToo() {
        XCTAssertEqual(ToasttyMessageCards.mainAction(for: Self.task()), Self.merge)
        let merged = RemoteTaskPullRequest(number: 506, url: Self.pullRequestURL, state: .merged)
        XCTAssertNil(ToasttyMessageCards.mainAction(for: Self.task(pullRequest: merged)))
        XCTAssertNil(ToasttyMessageCards.mainAction(for: Self.task(group: .done)))
        XCTAssertNil(ToasttyMessageCards.mainAction(for: Self.task(hasRecord: false)))
        XCTAssertEqual(ToasttyMessageCards.mainAction(for: Self.readyWithoutPullRequest()), Self.complete)
        XCTAssertNil(ToasttyMessageCards.mainAction(for: Self.readyWithoutPullRequest(group: .done)))
    }

    // MARK: - A task with no pull request

    private static let complete = RemoteTaskActionItem(action: .markDone, title: "Complete Task")

    /// A task that is ready for review with no pull request, as the Mac's
    /// board gives it: its control is Complete Task.
    private static func readyWithoutPullRequest(group: RemoteTaskGroup = .needsYou) -> RemoteTaskSummary {
        task(group: group, pullRequest: nil, mergeControl: RemoteTaskMergeControl(kind: .completeTask, title: "Complete Task", action: complete))
    }

    func testAReviewWithoutAPullRequestOffersTheTasksCompleteTask() throws {
        guard case .review(let review) = Self.presentation(Self.readyWithoutPullRequest()) else { return XCTFail("not a review") }
        XCTAssertEqual(review.action, Self.complete)
        XCTAssertNil(review.pullRequest)
        XCTAssertNil(review.checks)
        XCTAssertNil(review.status)

        guard case .review(let readOnly) = Self.presentation(Self.readyWithoutPullRequest(), canAct: false) else {
            return XCTFail("not a review")
        }
        XCTAssertNil(readOnly.action)

        // A task that is not ready for review has the Archive control: the
        // card offers no button for it.
        let working = Self.task(pullRequest: nil, mergeControl: RemoteTaskMergeControl(kind: .archive, title: "Archive Task…", action: Self.archive))
        guard case .review(let notReady) = Self.presentation(working) else { return XCTFail("not a review") }
        XCTAssertNil(notReady.action)

        // A Complete Task control beside a pull request is not this card's
        // to run: the card would say the pull request and complete the task.
        let withPullRequest = Self.task(mergeControl: RemoteTaskMergeControl(kind: .completeTask, title: "Complete Task", action: Self.complete))
        guard case .review(let both) = Self.presentation(withPullRequest) else { return XCTFail("not a review") }
        XCTAssertNil(both.action)

        // Completed: the card closes to one line.
        guard case .closed(let closed) = Self.presentation(Self.readyWithoutPullRequest(group: .done)) else {
            return XCTFail("open after Complete Task")
        }
        XCTAssertEqual(closed.text, "Done")
    }

    // MARK: - The message's buttons

    /// The message's Copy and Reply go in its last card only when the block
    /// of cards ends the message.
    func testTheLastCardHoldsTheMessagesButtonsOnlyWhenTheCardsEndTheMessage() {
        let ending = Self.message(Self.cardJSON)
        XCTAssertEqual(ToasttyMessageCards.lastCardGroup(in: ending)?.cards.map(\.id), ["review-506"])
        XCTAssertNil(ToasttyMessageCards.lastCardGroup(in: ending + "\n\nI merge it once you say so."))
        XCTAssertNil(ToasttyMessageCards.lastCardGroup(in: "No cards here."))
        // A broken block is text, so the message ends with text.
        XCTAssertNil(ToasttyMessageCards.lastCardGroup(in: Self.message(#"{"cards": []}"#)))
        // Two blocks: the last one ends the message.
        let second = Self.cardJSON.replacingOccurrences(of: "review-506", with: "review-507")
        let twoBlocks = ending + "\n\nAlso:\n\n```toastty-cards\n\(second)\n```"
        XCTAssertEqual(ToasttyMessageCards.lastCardGroup(in: twoBlocks)?.cards.map(\.id), ["review-507"])
    }

    // MARK: - A review that is over

    func testAReviewClosesWhenItsPullRequestMergesOrItsTaskFinishes() throws {
        let merged = RemoteTaskPullRequest(number: 506, url: Self.pullRequestURL, state: .merged)
        let cases: [(RemoteTaskSummary, ToasttyClosedCard.Reason, String)] = [
            // GitHub merged it while the task space is open: the control
            // offers no merge, and the card is closed.
            (Self.task(pullRequest: merged, mergeControl: RemoteTaskMergeControl(kind: .done, title: "Done · PR #506")), .merged, "PR #506 merged"),
            (Self.task(group: .toShip, pullRequest: Self.task().pullRequest, mergeControl: nil), .merged, "PR #506 merged"),
            (Self.task(group: .done, pullRequest: merged, mergeControl: nil), .merged, "PR #506 merged"),
            (Self.task(group: .done, pullRequest: nil, mergeControl: nil), .done, "Done"),
            (Self.task(group: .archived, mergeControl: nil), .archived, "Archived"),
        ]
        for (task, reason, text) in cases {
            guard case .closed(let closed) = Self.presentation(task) else {
                XCTFail("open for \(task.group) \(String(describing: task.pullRequest?.state))")
                continue
            }
            XCTAssertEqual(closed.reason, reason)
            XCTAssertEqual(closed.text, text)
        }
    }

    // MARK: - A card that cannot draw as its kind

    func testACardForAnUnknownTaskOrKindDrawsPlain() {
        XCTAssertEqual(Self.presentation(nil), .plain(task: nil))
        // A task space that Toastty only watches has no record.
        XCTAssertEqual(Self.presentation(Self.task(hasRecord: false)), .plain(task: nil))
        let poll = CoordinatorMessageCard(id: "q", taskID: Self.taskID, kindName: "poll", text: "A or B?")
        XCTAssertEqual(Self.presentation(Self.task(), card: poll), .plain(task: Self.task()))
    }

    // MARK: - The card's text

    /// A folded card shows its first block, and all of the labeled lines
    /// that the coordinator's instructions ask for: a list at the start
    /// counts as one block.
    func testAFoldedTextShowsItsFirstBlockOrTheListItStartsWith() {
        func shown(_ text: String) -> (shown: Int, all: Int) {
            let blocks = ToasttyMarkdownText.blocks(text)
            return (ToasttyMessageCardText.firstBlockCount(blocks), blocks.count)
        }
        let labeled = "- **Changes:** rows take one line.\n- **Proof:** screenshots.\n- **Not covered:** the iPad.\n- **For you:** merge it."
        XCTAssertEqual(shown(labeled).shown, 4)
        XCTAssertEqual(shown(labeled).all, 4, "Nothing waits behind Show all")
        // An item with a nested list, and a numbered list, are one list too.
        XCTAssertEqual(shown("- **Changes:** two parts:\n  - the Mac\n  - the iPhone\n- **Proof:** checks pass.").shown, 4)
        XCTAssertEqual(shown("1. Changes.\n2. Proof.").shown, 2)
        // Text after the list still folds.
        XCTAssertEqual(shown(labeled + "\n\nA paragraph after the list.").shown, 4)
        XCTAssertEqual(shown(labeled + "\n\nA paragraph after the list.").all, 5)
        // A text that starts with a paragraph shows that paragraph only.
        XCTAssertEqual(shown("It changes the dot.\n\n- Not covered: the iPhone.").shown, 1)
        XCTAssertEqual(shown("").shown, 0)
    }
}
