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
/// message; a merge under way that takes the button away, leaves it enabled,
/// or says itself in the header too; a merge under way that a device without
/// the button does not show; a card that stays open after its pull request merged or its
/// task finished; a card for a task that the host does not know, for a
/// watched task space, or of an unknown kind, drawn with buttons; the
/// checks said twice; the tasks of cards in a user's message counted; a
/// card's labeled lines folded after the first line.
///
/// For stopped cards, released cards and notes: a stopped card that stays open after its task moved on, or that
/// opens for an unread turn or a question; a stopped card's button that
/// the task does not offer, or one on a device that may not act; a stopped
/// cleanup after a merge drawn as a merged card; a released card for a task
/// that is not a release; a note that repeats its task's title or keeps a
/// link that opens from the line; one-line cards that do not share a box,
/// or a card inside a run of lines; a message with cards that the rows above
/// the message field do not list, or a block that Show in chat does not find.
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

    // MARK: - Shortcuts to the task's Scratchpads

    func testACardShowsThreeScratchpadsAndAControlForTheRest() {
        func list(_ count: Int, showsAll: Bool = false) -> ToasttyMessageCardShortcutList {
            ToasttyMessageCardShortcutList(
                (0..<count).map { RemoteTaskScratchpad(documentID: UUID(), title: "\($0)") }, showsAll: showsAll
            )
        }
        XCTAssertEqual(list(0).shown.map(\.title), [])
        XCTAssertEqual(list(1).shown.map(\.title), ["0"])
        XCTAssertEqual(list(3).shown.map(\.title), ["0", "1", "2"])
        XCTAssertEqual(list(3).moreCount, 0)
        XCTAssertEqual(list(5).shown.map(\.title), ["0", "1", "2"])
        XCTAssertEqual(list(5).moreCount, 2)
        XCTAssertEqual(list(5, showsAll: true).shown.count, 5)
        XCTAssertEqual(list(5, showsAll: true).moreCount, 0)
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
    #if !os(Linux)
    func testTheSpokenMessageNamesTheCards() {
        let spoken = ToasttyOfferGroupView.spokenText(of: Self.message(Self.cardJSON))
        XCTAssertTrue(spoken.hasSuffix("1 card"), spoken)
        XCTAssertFalse(spoken.contains("review-506"), spoken)
    }
    #endif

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

    /// From the tap to the end of the merge, the disabled button says that
    /// it merges, and the header does not. The record draws it, so a
    /// relaunch and another device draw the same.
    func testAMergeUnderWayKeepsTheButtonDisabledWithItsTitle() throws {
        let starting = RemoteTaskMergeControl(
            kind: .merge, title: "Merge PR #506", action: Self.merge, menu: [Self.archive], isMergeStarting: true
        )
        let merging = RemoteTaskMergeControl(kind: .merging, title: "Merging PR #506…")
        for state in [RemoteTaskPullRequestState.open, .draft] {
            for control in [starting, merging] {
                let task = Self.task(
                    pullRequest: RemoteTaskPullRequest(number: 506, url: Self.pullRequestURL, state: state, checks: .passing),
                    mergeControl: control
                )
                guard case .review(let review) = Self.presentation(task) else { return XCTFail("not a review") }
                XCTAssertEqual(review.buttonTitle, "Merging PR #506…")
                XCTAssertNil(review.action)
                XCTAssertNil(review.status)
                XCTAssertEqual(review.checks, .passing)
                XCTAssertNil(ToasttyMessageCards.mainAction(for: task))

                // A device that may not act draws no button: its header says it.
                guard case .review(let readOnly) = Self.presentation(task, canAct: false) else { return XCTFail("not a review") }
                XCTAssertNil(readOnly.buttonTitle)
                XCTAssertEqual(readOnly.status, "Merging PR #506…")
            }
        }

        // The merge stopped: the record offers it again, or says what holds it.
        guard case .review(let stopped) = Self.presentation(Self.task()) else { return XCTFail("not a review") }
        XCTAssertEqual(stopped.buttonTitle, "Merge PR #506")
        XCTAssertEqual(stopped.action, Self.merge)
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

    // MARK: - Archive Task… on a card with only Reply

    /// A card that shows no other button for its task offers the task's
    /// own Archive, while the record offers it and the device may act: a
    /// review of a task with no pull request that is not ready, or one whose
    /// pull request cannot merge yet, and a stop with no action of its own.
    func testACardWithOnlyReplyOffersTheTasksArchive() throws {
        let notReady = Self.task(pullRequest: nil, mergeControl: RemoteTaskMergeControl(
            kind: .archive, title: "Archive Task…", action: Self.archive
        ))
        let failing = Self.task(
            pullRequest: RemoteTaskPullRequest(number: 506, url: Self.pullRequestURL, state: .open, checks: .failing),
            mergeControl: RemoteTaskMergeControl(
                kind: .openPullRequest, title: "Open PR #506", detail: "Checks failing", menu: [Self.merge, Self.archive]
            )
        )
        for task in [notReady, failing] {
            guard case .review(let review) = Self.presentation(task) else { return XCTFail("not a review") }
            XCTAssertNil(review.buttonTitle)
            XCTAssertEqual(review.archive, Self.archive)
            XCTAssertEqual(ToasttyMessageCards.replyCardArchive(Self.card, task: task, canActOnTasks: true), Self.archive)
            // A device that may not act on tasks shows no button.
            XCTAssertNil(ToasttyMessageCards.replyCardArchive(Self.card, task: task, canActOnTasks: false))
            // The task's menu is the record's own word for the archive.
            var inMenu = task
            inMenu.mergeControl = nil
            inMenu.actions = [Self.archiveItem]
            XCTAssertEqual(ToasttyMessageCards.replyCardArchive(Self.card, task: inMenu, canActOnTasks: true), Self.archiveItem)
            // A record that offers no archive gets no button.
            var noArchive = task
            noArchive.mergeControl?.menu.removeAll { $0.action == .archive }
            if noArchive.mergeControl?.action?.action == .archive { noArchive.mergeControl?.action = nil }
            XCTAssertNil(ToasttyMessageCards.replyCardArchive(Self.card, task: noArchive, canActOnTasks: true))
        }

        // A stop with no action of its own and no terminal to show.
        let stop = Self.stoppedTask(attention: .setupFailed, taskSpace: nil, actions: [Self.archiveItem])
        XCTAssertEqual(ToasttyMessageCards.replyCardArchive(Self.stoppedCard, task: stop, canActOnTasks: true), Self.archiveItem)
        // Both desktop apps show Show Terminal. The phone, which cannot
        // show the terminal, offers the archive.
        let inTerminal = Self.stoppedTask(attention: .agentNeedsInput, actions: [Self.archiveItem])
        #if os(macOS) || os(Linux)
        XCTAssertNil(ToasttyMessageCards.replyCardArchive(Self.stoppedCard, task: inTerminal, canActOnTasks: true))
        #else
        XCTAssertEqual(ToasttyMessageCards.replyCardArchive(Self.stoppedCard, task: inTerminal, canActOnTasks: true), Self.archiveItem)
        #endif

        // The hosts check a click with the same rule, for the card clicked.
        XCTAssertEqual(ToasttyMessageCards.cardAction(.archive, for: notReady, card: Self.card), Self.archive)
        XCTAssertNil(ToasttyMessageCards.cardAction(.archive, for: notReady))
    }

    /// A card with another button for its task keeps that button alone.
    func testACardWithAnotherButtonOffersNoArchiveTask() {
        let merging = Self.task(mergeControl: RemoteTaskMergeControl(kind: .merging, title: "Merging PR #506…", menu: [Self.archive]))
        let cases: [(RemoteTaskSummary, CoordinatorMessageCard)] = [
            (Self.task(), Self.card),
            (merging, Self.card),
            (Self.readyWithoutPullRequest(), Self.card),
            (Self.stoppedTask(attention: .setupFailed, actions: [Self.retry, Self.archiveItem]), Self.stoppedCard),
            (Self.stoppedTask(attention: .taskSpaceClosed, actions: [Self.archiveItem]), Self.stoppedCard),
        ]
        for (task, card) in cases {
            XCTAssertNil(ToasttyMessageCards.replyCardArchive(card, task: task, canActOnTasks: true), "\(task.mergeControl?.title ?? task.statusLine)")
        }
        // The stopped card's own Archive stays its amber button.
        guard case .stopped(let closedSpace) = Self.presentation(
            Self.stoppedTask(attention: .taskSpaceClosed, actions: [Self.archiveItem]), card: Self.stoppedCard
        ) else { return XCTFail("not stopped") }
        XCTAssertEqual(closedSpace.action, Self.archiveItem)
        XCTAssertNil(closedSpace.archive)

        // Released cards, notes, closed lines and plain cards have none.
        let archivable = Self.task(pullRequest: nil, mergeControl: RemoteTaskMergeControl(
            kind: .archive, title: "Archive Task…", action: Self.archive
        ))
        for kind in ["released", "note", "poll"] {
            let card = CoordinatorMessageCard(id: kind, taskID: Self.taskID, kindName: kind, text: "Text.")
            XCTAssertNil(ToasttyMessageCards.replyCardArchive(card, task: archivable, canActOnTasks: true), kind)
        }
        XCTAssertNil(ToasttyMessageCards.replyCardArchive(Self.card, task: Self.task(group: .done), canActOnTasks: true))
        // A card for another task never archives this one.
        let other = CoordinatorMessageCard(id: "other", taskID: UUID(), kindName: "review", text: "")
        XCTAssertNil(ToasttyMessageCards.replyCardArchive(other, task: archivable, canActOnTasks: true))
    }

    /// The host reads the record again on a click and on the archive's
    /// confirm: a card that now shows another button does not archive,
    /// and the user reads why. After the archive the card is one line.
    func testALateArchiveTaskClickIsRefusedAndTheArchiveClosesTheCard() throws {
        let failing = Self.task(
            pullRequest: RemoteTaskPullRequest(number: 506, url: Self.pullRequestURL, state: .open, checks: .failing),
            mergeControl: RemoteTaskMergeControl(
                kind: .openPullRequest, title: "Open PR #506", detail: "Checks failing", menu: [Self.merge, Self.archive]
            )
        )
        XCTAssertNil(ToasttyMessageCards.cardArchiveRefusal(Self.card, current: failing, canActOnTasks: true))
        // The checks passed: the card offers Merge now.
        XCTAssertEqual(
            ToasttyMessageCards.cardArchiveRefusal(Self.card, current: Self.task(), canActOnTasks: true),
            "The card now offers Merge PR #506 instead. Nothing was archived."
        )
        XCTAssertEqual(
            ToasttyMessageCards.cardArchiveRefusal(Self.card, current: nil, canActOnTasks: true),
            "Toastty no longer has this task."
        )
        XCTAssertEqual(
            ToasttyMessageCards.cardArchiveRefusal(Self.card, current: failing, canActOnTasks: false),
            "The task does not offer Archive Task now: Ready for review"
        )

        guard case .closed(let closed) = Self.presentation(Self.task(group: .archived, pullRequest: nil, mergeControl: nil)) else {
            return XCTFail("open after the archive")
        }
        XCTAssertEqual(closed.text, "Archived")
        guard case .closed(let stopped) = Self.presentation(
            Self.stoppedTask(group: .archived, attention: nil), card: Self.stoppedCard
        ) else { return XCTFail("open after the archive") }
        XCTAssertEqual(stopped.text, "Archived")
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

    // MARK: - A stopped card

    private static let retry = RemoteTaskActionItem(action: .retry, title: "Retry Setup")
    private static let cleanUp = RemoteTaskActionItem(action: .cleanUp, title: "Clean Up")
    private static let archiveItem = RemoteTaskActionItem(action: .archive, title: "Archive…")

    private static func stoppedTask(
        group: RemoteTaskGroup = .needsYou,
        attention: RemoteTaskAttention?,
        pullRequest: RemoteTaskPullRequest? = nil,
        taskSpace: UUID? = UUID(),
        mergeControl: RemoteTaskMergeControl? = nil,
        actions: [RemoteTaskActionItem] = []
    ) -> RemoteTaskSummary {
        RemoteTaskSummary(
            id: taskID, title: "Fix the dot", group: group, statusLine: "⚠ setup failed",
            stageTitle: "Needs you", stageReason: "create_hook exited 1", taskSpaceWorkspaceID: taskSpace,
            pullRequest: pullRequest, activityAt: Date(timeIntervalSince1970: 0), mergeControl: mergeControl,
            actions: actions, attention: attention
        )
    }

    private static let stoppedCard = CoordinatorMessageCard(id: "stopped-dot", taskID: taskID, kindName: "stopped", text: "Setup failed twice.")

    func testAStoppedCardOffersTheTasksOwnActionForItsStop() throws {
        struct NotStopped: Error {}
        func stopped(_ task: RemoteTaskSummary, canAct: Bool = true) throws -> ToasttyStoppedCard {
            guard case .stopped(let stopped) = Self.presentation(task, card: Self.stoppedCard, canAct: canAct) else {
                XCTFail("not stopped: \(Self.presentation(task, card: Self.stoppedCard))")
                throw NotStopped()
            }
            return stopped
        }
        let setupFailed = try stopped(Self.stoppedTask(attention: .setupFailed, taskSpace: nil, actions: [Self.retry]))
        XCTAssertEqual(setupFailed.action, Self.retry)
        XCTAssertFalse(setupFailed.showsTerminal)
        XCTAssertNil(setupFailed.hint, "A stop that a button fixes needs no hint")
        XCTAssertEqual(setupFailed.reason, "Setup failed")

        // A cleanup that stopped after the merge is a stop, not a merged
        // card; its Clean Up is in the task's menu and its Merge control.
        let merged = RemoteTaskPullRequest(number: 506, url: Self.pullRequestURL, state: .merged)
        let cleanup = try stopped(Self.stoppedTask(
            attention: .cleanupStopped, pullRequest: merged,
            mergeControl: RemoteTaskMergeControl(kind: .cleanupStopped, title: "Cleanup Stopped · PR #506", menu: [Self.cleanUp]),
            actions: [Self.cleanUp]
        ))
        XCTAssertEqual(cleanup.action, Self.cleanUp)
        XCTAssertEqual(try stopped(Self.stoppedTask(attention: .taskSpaceClosed, actions: [Self.archiveItem])).action, Self.archiveItem)

        // A stop that waits in the terminal opens the task's space, on the
        // Mac and on Linux: the phone has no terminal.
        for attention in [RemoteTaskAttention.startWaitsInTerminal, .agentNeedsInput, .agentError] {
            let waiting = try stopped(Self.stoppedTask(attention: attention, actions: [Self.archiveItem]))
            XCTAssertNil(waiting.action, "\(attention)")
            #if os(macOS) || os(Linux)
            XCTAssertTrue(waiting.showsTerminal, "\(attention)")
            XCTAssertNil(waiting.hint, "\(attention)")
            #else
            // The phone says where to answer instead.
            XCTAssertFalse(waiting.showsTerminal, "\(attention)")
            XCTAssertEqual(waiting.hint, attention == .agentError
                ? "The error is in the task's terminal on your Mac."
                : "Answer in the task's terminal on your Mac.", "\(attention)")
            #endif
            // Without its task space there is no terminal to show.
            XCTAssertFalse(try stopped(Self.stoppedTask(attention: attention, taskSpace: nil)).showsTerminal)
        }

        // No button that the task does not offer now, and none on a device
        // that may not act on tasks.
        XCTAssertNil(try stopped(Self.stoppedTask(attention: .setupFailed, actions: [])).action)
        XCTAssertNil(try stopped(Self.stoppedTask(attention: .setupFailed, actions: [Self.archiveItem])).action)
        XCTAssertNil(try stopped(Self.stoppedTask(attention: .setupFailed, actions: [Self.retry]), canAct: false).action)

        // The hosts check a click with the same rule.
        XCTAssertEqual(ToasttyMessageCards.cardAction(.retry, for: Self.stoppedTask(attention: .setupFailed, actions: [Self.retry])), Self.retry)
        XCTAssertNil(ToasttyMessageCards.cardAction(.retry, for: Self.stoppedTask(attention: .agentFinished, actions: [Self.retry])))
        XCTAssertNil(ToasttyMessageCards.cardAction(.merge, for: Self.stoppedTask(attention: .setupFailed, actions: [Self.retry])))
        XCTAssertEqual(ToasttyMessageCards.cardAction(.merge, for: Self.task()), Self.merge)
    }

    func testAStoppedCardClosesWhenItsTaskNoLongerStops() {
        let cases: [(RemoteTaskSummary, ToasttyClosedCard.Reason)] = [
            // Running again, or idle, or the agent waits with an unread
            // turn or a question: the stop is over.
            (Self.stoppedTask(group: .running, attention: nil), .resolved),
            (Self.stoppedTask(group: .idle, attention: nil), .resolved),
            (Self.stoppedTask(attention: .agentFinished), .resolved),
            (Self.stoppedTask(attention: .awaitingReply), .resolved),
            (Self.stoppedTask(attention: .review), .resolved),
            // An older Mac does not say why: the card does not claim a stop.
            (Self.stoppedTask(attention: nil), .resolved),
            (Self.stoppedTask(group: .done, attention: nil), .done),
            (Self.stoppedTask(group: .archived, attention: nil), .archived),
            (Self.stoppedTask(group: .toShip, attention: nil, pullRequest: RemoteTaskPullRequest(number: 506, url: Self.pullRequestURL, state: .merged)), .merged),
        ]
        for (task, reason) in cases {
            let presentation = Self.presentation(task, card: Self.stoppedCard)
            guard case .closed(let closed) = presentation else {
                XCTFail("open for \(task.group) \(String(describing: task.attention)): \(presentation)")
                continue
            }
            XCTAssertEqual(closed.reason, reason)
            XCTAssertFalse(presentation.isWaiting)
            XCTAssertTrue(presentation.isRow)
        }
        XCTAssertEqual(ToasttyClosedCard(task: Self.stoppedTask(attention: nil), reason: .resolved).text, "Resolved")
    }

    // MARK: - A released card

    func testAReleasedCardShowsTheTagsOfAReleaseTask() {
        let card = CoordinatorMessageCard(id: "released-0101", taskID: Self.taskID, kindName: "released", text: "Shipped two tasks.")
        var release = Self.stoppedTask(group: .done, attention: nil)
        release.release = RemoteTaskRelease(tags: ["v0.10.1", "ios-v0.1.0"])
        let presentation = Self.presentation(release, card: card)
        XCTAssertEqual(presentation, .released(ToasttyReleasedCard(task: release, tags: ["v0.10.1", "ios-v0.1.0"])))
        XCTAssertFalse(presentation.isWaiting)
        XCTAssertFalse(presentation.isRow)
        // A task that is not a release shows the coordinator's text only.
        let other = Self.stoppedTask(group: .done, attention: nil)
        XCTAssertEqual(Self.presentation(other, card: card), .plain(task: other))
    }

    // MARK: - A note

    func testANoteTakesItsIconFromTheTasksStage() {
        let card = CoordinatorMessageCard(id: "note-dot", taskID: Self.taskID, kindName: "note", text: "Merged.")
        func icon(_ task: RemoteTaskSummary) -> ToasttyNoteRow.Icon? {
            guard case .note(let note) = Self.presentation(task, card: card) else { return nil }
            return note.icon
        }
        let merged = RemoteTaskPullRequest(number: 506, url: Self.pullRequestURL, state: .merged)
        XCTAssertEqual(icon(Self.stoppedTask(group: .toShip, attention: nil)), .merged)
        XCTAssertEqual(icon(Self.stoppedTask(group: .done, attention: nil, pullRequest: merged)), .merged)
        XCTAssertEqual(icon(Self.stoppedTask(group: .done, attention: nil)), .done)
        XCTAssertEqual(icon(Self.stoppedTask(group: .archived, attention: nil)), .archived)
        var starting = Self.stoppedTask(group: .running, attention: nil)
        starting.mark = .starting
        XCTAssertEqual(icon(starting), .new)
        XCTAssertEqual(icon(Self.stoppedTask(group: .running, attention: nil)), .other)
        XCTAssertEqual(icon(Self.stoppedTask(attention: .setupFailed)), .other)
        // A note never waits, and it is one line.
        let presentation = Self.presentation(Self.task(), card: card)
        XCTAssertFalse(presentation.isWaiting)
        XCTAssertTrue(presentation.isRow)
    }

    func testANotesLineNamesItsTaskOnceAndOpensNoLink() throws {
        let task = Self.stoppedTask(group: .toShip, attention: nil)
        let text = "PR 537 merged. [Old title](toastty://task/\(Self.taskID.uuidString)) comes to you after its tests.\n\nThe second paragraph."
        let line = ToasttyNoteRow.line(of: text, task: task)
        XCTAssertTrue(line.namesTask)
        // The task's title now, not the one the coordinator wrote, and only
        // the first paragraph, on one line.
        XCTAssertEqual(String(line.text.characters), "PR 537 merged. Fix the dot comes to you after its tests.")
        XCTAssertFalse(line.text.runs.contains { $0.link != nil })
        let title = try XCTUnwrap(line.text.range(of: "Fix the dot"))
        XCTAssertEqual(line.text[title].inlinePresentationIntent, .stronglyEmphasized)

        // A link to another task is bold too, and a line that does not link
        // its own task starts with its title, so that it names it.
        let other = ToasttyNoteRow.line(
            of: "Your yes went\nto [Free disk space](toastty://task/\(UUID().uuidString)).", task: task
        )
        XCTAssertFalse(other.namesTask)
        XCTAssertEqual(String(other.text.characters), "Fix the dot · Your yes went to Free disk space.")
        let start = try XCTUnwrap(other.text.range(of: "Fix the dot"))
        XCTAssertEqual(other.text[start].inlinePresentationIntent, .stronglyEmphasized)
        XCTAssertEqual(String(ToasttyNoteRow.line(of: "", task: task).text.characters), "Fix the dot")
    }

    // MARK: - Lines share a box

    func testOneLineCardsNextToEachOtherShareABox() {
        func shown(_ id: String, _ presentation: ToasttyMessageCardPresentation) -> ToasttyShownCard {
            ToasttyShownCard(card: CoordinatorMessageCard(id: id, taskID: Self.taskID, kindName: "note"), presentation: presentation)
        }
        let note = ToasttyMessageCardPresentation.note(ToasttyNoteRow(task: Self.task()))
        let closed = ToasttyMessageCardPresentation.closed(ToasttyClosedCard(task: Self.task(), reason: .done))
        let review = ToasttyMessageCardPresentation.review(ToasttyReviewCard(task: Self.task(), canActOnTasks: true))
        let parts = ToasttyMessageCardPart.parts([
            shown("a", note), shown("b", closed), shown("c", review), shown("d", note), shown("e", .plain(task: nil)),
        ])
        XCTAssertEqual(parts.map(\.id), [.rows("a"), .card("c"), .rows("d"), .card("e")])
        guard case .rows(let rows) = parts.first else { return XCTFail("no box first") }
        XCTAssertEqual(rows.map(\.id), ["a", "b"])
        // No card's ID passes for a box's, so only the last part holds the
        // message's buttons.
        let lookalike = ToasttyMessageCardPart.parts([shown("deploy", note), shown("rows-deploy", review)])
        XCTAssertEqual(Set(lookalike.map(\.id)).count, 2)
    }

    // MARK: - The transcript's cards

    private static func row(_ sequence: UInt64, _ content: ToasttyTranscriptRow.Content) -> ToasttyTranscriptRow {
        ToasttyTranscriptRow(
            id: ToasttyTranscriptRowID(
                projectionRunID: UUID(uuidString: "0B9C8D4E-1F00-4A5B-9C6D-7E8F90A1B2C3")!,
                projectionGeneration: 1,
                conversationID: UUID(uuidString: "5D2E7C1A-3B4F-4E6D-8A9B-0C1D2E3F4A5B")!,
                sequence: sequence
            ),
            timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(sequence)),
            provider: .claude,
            content: content,
            eventID: "event-\(sequence)"
        )
    }

    private static func cardsMessage(_ cards: [(String, UUID, String)], before: String = "Two things.") -> String {
        let json = cards.map { #"{"id": "\#($0.0)", "task": "\#($0.1.uuidString)", "kind": "\#($0.2)", "text": "Words."}"# }
        return "\(before)\n\n```toastty-cards\n[\(json.joined(separator: ","))]\n```"
    }

    /// The transcript's messages with cards: the rows above the message field
    /// list them, and Show in chat scrolls to the block that draws the card,
    /// also in a long message that draws as several.
    func testTheTranscriptFindsItsMessagesWithCards() throws {
        let long = String(repeating: "A long paragraph about the work that the task did and what it checked. ", count: 60)
        let rows = [
            // A user's message with a block is not the coordinator's.
            Self.row(1, .userMessage(text: Self.cardsMessage([("u", Self.taskID, "stopped")]), origin: .local)),
            Self.row(2, .assistantMessage(text: Self.cardsMessage([("review-1", Self.taskID, "review")]), phase: .final)),
            Self.row(3, .assistantMessage(text: "No cards here.", phase: .final)),
            Self.row(4, .assistantMessage(
                text: long + "\n\n" + Self.cardsMessage([("review-2", Self.taskID, "review")], before: "And the card:"), phase: .final
            )),
        ]
        let transcript = ToasttyPreparedTranscript(rows: rows)
        XCTAssertEqual(transcript.cardMessages.map(\.rowID), [rows[1].id, rows[3].id])
        XCTAssertEqual(transcript.cardMessages.map(\.timestamp), [rows[1].timestamp, rows[3].timestamp])
        XCTAssertEqual(transcript.cardMessages.flatMap(\.cards).map(\.id), ["review-1", "review-2"])
        XCTAssertEqual(transcript.cardBlocks.map(\.blockID.rowID), [rows[1].id, rows[3].id])
        let block = try XCTUnwrap(transcript.cardBlocks.last)
        XCTAssertGreaterThan(block.blockID.chunkIndex, 0)
        XCTAssertTrue(transcript.blocks.contains { $0.id == block.blockID })
    }

    // MARK: - The card's text

    /// A folded card shows its first block, and all of the labeled lines
    /// that the coordinator's instructions ask for: a list at the start
    /// counts as one block.
    /// Texts that compare as equal but are stored differently. On Linux they
    /// had different hashes as `NSString` keys, which ended the process once
    /// the cache grew.
    func testTheParsedTextCacheTakesEqualTextsInDifferentForms() {
        for number in 0..<200 {
            for text in ["caf\u{E9} \(number)", "cafe\u{301} \(number)"] {
                let blocks = ToasttyMarkdownParser.cachedBlocks(text)
                XCTAssertEqual(blocks.map { String($0.content.characters) }, [text])
            }
        }
    }

    func testAFoldedTextShowsItsFirstBlockOrTheListItStartsWith() {
        func shown(_ text: String) -> (shown: Int, all: Int) {
            let blocks = ToasttyMarkdownParser.cachedBlocks(text)
            return (ToasttyMessageCardTextFold.firstBlockCount(blocks), blocks.count)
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
