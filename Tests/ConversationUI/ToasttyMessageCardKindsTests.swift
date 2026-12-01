@testable import ConversationUI
import Foundation
import RemoteProtocol
import XCTest

/// The coordinator's notes, stopped cards and released cards, and the count
/// of the cards that wait for the user. Both test targets compile this file.
///
/// Failure modes covered: a stopped card that offers an action the task's
/// record does not offer, or the fix of another stop; Retry or Clean Up on a
/// device that may not act; Open Terminal on a device without the task's
/// terminal, or for a task whose space is closed; a stopped card that stays
/// red after its task goes on, or that closes while its cleanup still stops
/// after a merge; a released card for a task that is not a release; a note
/// whose icon claims a stage that the record does not have; notes that do
/// not share a box, or a box that swallows a card between them; a host
/// running an action that no card offers; the count that counts a card whose
/// task no longer waits, a note or a release, a task twice, or a card the
/// host cannot read; the count's jump to a card that is not the oldest.
@MainActor
final class ToasttyMessageCardKindsTests: XCTestCase {
    private static let taskID = UUID(uuidString: "D061E503-610A-4F4F-9427-BFFAADA9D295")!
    private static let otherTaskID = UUID(uuidString: "951EB8B6-0373-4172-9C68-A4EC9A12D50E")!
    private static let workspaceID = UUID(uuidString: "7E102FC6-E729-4F73-808B-F32DAA6485FF")!
    private static let retry = RemoteTaskActionItem(action: .retry, title: "Retry Setup")
    private static let cleanUp = RemoteTaskActionItem(action: .cleanUp, title: "Clean Up")
    private static let keepAsIs = RemoteTaskActionItem(action: .keepAsIs, title: "Keep As Is")
    private static let delete = RemoteTaskActionItem(action: .delete, title: "Delete Task")

    private static func task(
        id: UUID = taskID,
        hasRecord: Bool = true,
        group: RemoteTaskGroup = .needsYou,
        mark: RemoteTaskMark? = nil,
        stop: RemoteTaskStop? = .setupFailed,
        taskSpaceWorkspaceID: UUID? = workspaceID,
        pullRequest: RemoteTaskPullRequestState? = nil,
        mergeControl: RemoteTaskMergeControl? = nil,
        actions: [RemoteTaskActionItem] = [retry, delete],
        release: RemoteTaskRelease? = nil
    ) -> RemoteTaskSummary {
        RemoteTaskSummary(
            id: id, hasRecord: hasRecord, title: "Share the Minecraft mods site", group: group, mark: mark,
            statusLine: "⚠ setup failed", stageTitle: "Needs you", stageReason: "create_hook exited 1",
            taskSpaceWorkspaceID: taskSpaceWorkspaceID,
            pullRequest: pullRequest.map {
                RemoteTaskPullRequest(number: 91, url: URL(string: "https://github.com/example/toastty/pull/91")!, state: $0)
            },
            activityAt: Date(timeIntervalSince1970: 0), mergeControl: mergeControl, actions: actions,
            stop: stop, release: release
        )
    }

    private static func card(_ kind: String, id: String = "card", task: UUID = taskID, text: String = "Select Trust there.") -> CoordinatorMessageCard {
        CoordinatorMessageCard(id: id, taskID: task, kindName: kind, text: text)
    }

    private static func presentation(
        _ task: RemoteTaskSummary?,
        kind: String = "stopped",
        canAct: Bool = true,
        canOpenTerminal: Bool = true
    ) -> ToasttyMessageCardPresentation {
        .make(card(kind), task: task, canActOnTasks: canAct, canOpenTerminal: canOpenTerminal)
    }

    private static func stopped(_ presentation: ToasttyMessageCardPresentation) -> ToasttyStoppedCard? {
        if case .stopped(let card) = presentation { return card }
        return nil
    }

    // MARK: - Stopped

    func testAStoppedCardOffersTheFixThatTheRecordOffersForItsStop() throws {
        // A failed setup or move: Retry, with the record's own title.
        let setup = try XCTUnwrap(Self.stopped(Self.presentation(Self.task())))
        XCTAssertEqual(setup.fix, .task(Self.retry))
        XCTAssertEqual(setup.detail, "setup failed")
        let move = try XCTUnwrap(Self.stopped(Self.presentation(Self.task(
            stop: .moveFailed, actions: [RemoteTaskActionItem(action: .retry, title: "Retry Move")]
        ))))
        XCTAssertEqual(move.fix, .task(RemoteTaskActionItem(action: .retry, title: "Retry Move")))

        // A stopped cleanup after a merge: Clean Up from the control's menu.
        // The merged pull request does not close the card while the cleanup
        // still stops.
        let cleanup = Self.task(
            stop: .cleanupStopped, pullRequest: .merged,
            mergeControl: RemoteTaskMergeControl(kind: .cleanupStopped, title: "Cleanup Stopped · PR #91", menu: [Self.cleanUp, Self.keepAsIs]),
            actions: [Self.cleanUp, Self.keepAsIs]
        )
        XCTAssertEqual(Self.stopped(Self.presentation(cleanup))?.fix, .task(Self.cleanUp))
        XCTAssertTrue(Self.presentation(cleanup).waitsForUser)

        // A start that waits in the terminal, or an agent error: the
        // terminal, where the device shows it and the task space is open.
        for stop in [RemoteTaskStop.startWaitsInTerminal, .agentError] {
            let waits = Self.task(stop: stop, actions: [])
            XCTAssertEqual(Self.stopped(Self.presentation(waits))?.fix, .openTerminal, "\(stop)")
            XCTAssertNil(Self.stopped(Self.presentation(waits))?.hint)
            // A phone has no task terminal: the card says where to answer.
            let phone = try XCTUnwrap(Self.stopped(Self.presentation(waits, canOpenTerminal: false)))
            XCTAssertNil(phone.fix)
            XCTAssertNotNil(phone.hint)
            XCTAssertNil(Self.stopped(Self.presentation(Self.task(stop: stop, taskSpaceWorkspaceID: nil, actions: [])))?.fix)
        }
        XCTAssertEqual(Self.stopped(Self.presentation(Self.task(stop: .startWaitsInTerminal, actions: [])))?.detail, "did not start")
    }

    /// The block names only the kind: the buttons come from the record.
    func testAStoppedCardNeverOffersWhatTheRecordDoesNotOffer() {
        // The record offers no Retry, or a fix of another stop.
        XCTAssertNil(Self.stopped(Self.presentation(Self.task(actions: [Self.delete])))?.fix)
        XCTAssertNil(Self.stopped(Self.presentation(Self.task(actions: [Self.cleanUp])))?.fix)
        XCTAssertNil(Self.stopped(Self.presentation(Self.task(stop: .cleanupStopped, actions: [Self.retry])))?.fix)
        // A failed setup has no terminal to open.
        XCTAssertNil(Self.stopped(Self.presentation(Self.task(actions: [])))?.fix)
        XCTAssertNil(Self.stopped(Self.presentation(Self.task(actions: [])))?.hint)
        // A device that may not act on tasks gets no Retry.
        XCTAssertNil(Self.stopped(Self.presentation(Self.task(), canAct: false))?.fix)

        // A host runs a card's click only for an action a card offers now.
        XCTAssertEqual(ToasttyMessageCards.offeredAction(.retry, for: Self.task()), Self.retry)
        XCTAssertNil(ToasttyMessageCards.offeredAction(.delete, for: Self.task()))
        XCTAssertNil(ToasttyMessageCards.offeredAction(.cleanUp, for: Self.task()))
        XCTAssertNil(ToasttyMessageCards.offeredAction(.retry, for: Self.task(stop: nil)))
        XCTAssertNil(ToasttyMessageCards.offeredAction(.retry, for: Self.task(hasRecord: false)))
    }

    func testAStoppedCardClosesWhenItsTaskGoesOnOrFinishes() {
        guard case .closed(let goesOn) = Self.presentation(Self.task(group: .running, stop: nil)) else {
            return XCTFail("A task that runs again closes its stopped card")
        }
        XCTAssertEqual(goesOn.text, "No longer stopped")
        XCTAssertFalse(Self.presentation(Self.task(group: .running, stop: nil)).waitsForUser)
        guard case .closed(let done) = Self.presentation(Self.task(group: .done, stop: nil)) else {
            return XCTFail("A finished task closes its stopped card")
        }
        XCTAssertEqual(done.text, "Done")
        // A parent that reached To ship through its children merged nothing
        // itself: the line does not say "Merged".
        guard case .closed(let shipped) = Self.presentation(Self.task(group: .toShip, mark: .toShip, stop: nil)) else {
            return XCTFail("A task in To ship closes its stopped card")
        }
        XCTAssertEqual(shipped.text, "No longer stopped")
        // A watched task space or an unknown task: a plain box.
        XCTAssertEqual(Self.presentation(Self.task(hasRecord: false)), .plain(task: nil))
        XCTAssertEqual(Self.presentation(nil), .plain(task: nil))
    }

    // MARK: - Released

    func testAReleasedCardShowsTheTagsOfAReleaseTaskOnly() throws {
        let tags = [RemoteTaskRelease.Tag(tag: "v0.10.1", taskCount: 3), RemoteTaskRelease.Tag(tag: "ios-v0.1.0", taskCount: 0)]
        let shipped = Self.task(group: .done, mark: .done, stop: nil, actions: [],
                                release: RemoteTaskRelease(tags: tags, reportedAt: Date(timeIntervalSince1970: 100)))
        guard case .released(let released) = Self.presentation(shipped, kind: "released") else {
            return XCTFail("A finished release draws as a released card")
        }
        XCTAssertTrue(released.isReported)
        XCTAssertEqual(released.release.tags, tags)
        XCTAssertEqual(tags.map(ToasttyReleasedCard.shipsLine), ["ships 3 tasks", "ships no tracked task"])
        XCTAssertEqual(ToasttyReleasedCard.shipsLine(.init(tag: "v1", taskCount: 1)), "ships 1 task")
        XCTAssertFalse(Self.presentation(shipped, kind: "released").waitsForUser)

        // A release that has not reported yet.
        let running = Self.task(group: .running, stop: nil, release: RemoteTaskRelease(tags: [], reportedAt: nil))
        guard case .released(let underWay) = Self.presentation(running, kind: "released") else {
            return XCTFail("A release under way still draws as its card")
        }
        XCTAssertFalse(underWay.isReported)

        // Any other task is no release: a plain box, so a block cannot make
        // it look released.
        let other = Self.task(group: .done, stop: nil)
        XCTAssertEqual(Self.presentation(other, kind: "released"), .plain(task: other))
    }

    // MARK: - Notes

    func testANotesIconFollowsItsTasksStage() {
        func symbol(_ task: RemoteTaskSummary?) -> String {
            guard case .note(let note) = Self.presentation(task, kind: "note") else { return "not a note" }
            return note.symbol
        }
        XCTAssertEqual(symbol(Self.task(group: .toShip, mark: .toShip, stop: nil)), "checkmark")
        XCTAssertEqual(symbol(Self.task(group: .needsYou, mark: .review, stop: nil, pullRequest: .merged)), "checkmark")
        XCTAssertEqual(symbol(Self.task(group: .done, mark: .done, stop: nil)), "checkmark")
        XCTAssertEqual(symbol(Self.task(group: .archived, stop: nil)), "archivebox")
        XCTAssertEqual(symbol(Self.task(group: .running, mark: .starting, stop: nil)), "plus")
        XCTAssertEqual(symbol(Self.task(group: .running, stop: nil)), "arrow.right")
        XCTAssertEqual(symbol(Self.task(group: .needsYou, mark: .review, stop: nil)), "diamond")
        XCTAssertEqual(symbol(Self.task(group: .needsYou, mark: .question, stop: nil)), "questionmark")
        XCTAssertEqual(symbol(Self.task()), "exclamationmark")
        XCTAssertEqual(symbol(Self.task(group: .idle, mark: .waiting, stop: nil)), "clock")
        // A task that the host does not know: the line without a chip.
        XCTAssertEqual(Self.presentation(nil, kind: "note"), .note(ToasttyNoteRow(task: nil)))
        XCTAssertFalse(Self.presentation(Self.task(), kind: "note").waitsForUser)
    }

    func testNotesThatFollowEachOtherShareOneBox() {
        let cards = ["note", "note", "review", "note", "stopped", "note", "note", "note"].enumerated().map { index, kind in
            Self.card(kind, id: "c\(index)")
        }
        let segments = ToasttyMessageCardSegment.segments(cards)
        XCTAssertEqual(segments.map { $0.cards.map(\.id) }, [["c0", "c1"], ["c2"], ["c3"], ["c4"], ["c5", "c6", "c7"]])
        XCTAssertEqual(segments.map(\.id), ["c0", "c2", "c3", "c4", "c5"])
        XCTAssertEqual(ToasttyMessageCardSegment.segments([Self.card("review", id: "only")]).map(\.id), ["only"])
    }

    // MARK: - The count

    private static let reviewTaskID = UUID(uuidString: "6A1C0A52-1F0E-4C55-9C3B-4B7E4B0D1A01")!

    private static func rowID(_ sequence: UInt64) -> ToasttyTranscriptRowID {
        ToasttyTranscriptRowID(
            projectionRunID: UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!,
            projectionGeneration: 1,
            conversationID: UUID(uuidString: "00000000-0000-0000-0000-0000000000BB")!,
            sequence: sequence
        )
    }

    private static func message(_ sequence: UInt64, _ cards: [(id: String, task: UUID, kind: String)]) -> ToasttyCardMessage {
        let json = cards.map { #"{"id": "\#($0.id)", "task": "\#($0.task.uuidString)", "kind": "\#($0.kind)", "text": "Words."}"# }
            .joined(separator: ", ")
        return ToasttyCardMessage(rowID: rowID(sequence), text: "Here.\n\n```toastty-cards\n{\"cards\": [\(json)]}\n```")
    }

    private static func review(_ group: RemoteTaskGroup = .needsYou, mark: RemoteTaskMark? = .review) -> RemoteTaskSummary {
        RemoteTaskSummary(
            id: reviewTaskID, title: "Remote run build cache cleanup", group: group, mark: mark,
            statusLine: "Ready for your review", stageTitle: "Review", stageReason: "PR open, agent idle",
            activityAt: Date(timeIntervalSince1970: 0)
        )
    }

    private static func waiting(_ messages: [ToasttyCardMessage], _ tasks: [RemoteTaskSummary]) -> ToasttyWaitingCards {
        ToasttyWaitingCards.make(
            messages: messages,
            cards: ToasttyMessageCards(
                tasks: Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) }),
                canActOnTasks: true,
                actions: ToasttyMessageCardActions(run: { _, _ in })
            )
        )
    }

    func testTheCountFollowsWhetherEachCardsTaskStillWaits() {
        let messages = [
            Self.message(2, [("review-506", Self.reviewTaskID, "review")]),
            Self.message(5, [("note-1", Self.otherTaskID, "note"), ("stopped-1", Self.taskID, "stopped"),
                             ("release", Self.otherTaskID, "released")]),
        ]
        let both = Self.waiting(messages, [Self.review(), Self.task()])
        XCTAssertEqual(both.cards.map(\.cardID), ["review-506", "stopped-1"])
        XCTAssertEqual(both.cards.first?.rowID, Self.rowID(2), "The count jumps to the oldest card")
        XCTAssertEqual(ToasttyWaitingCards.title(count: both.cards.count), "2 cards wait for you ↑")

        // The stopped task runs again: its card no longer counts, though
        // the user never scrolled to it.
        let afterRetry = Self.waiting(messages, [Self.review(), Self.task(group: .running, stop: nil)])
        XCTAssertEqual(afterRetry.cards.map(\.cardID), ["review-506"])
        XCTAssertEqual(ToasttyWaitingCards.title(count: 1), "1 card waits for you ↑")

        // The review merges, or its agent works on it again: it no longer
        // waits for the user.
        XCTAssertTrue(Self.waiting(messages, [Self.review(.toShip, mark: .toShip)]).cards.isEmpty)
        XCTAssertTrue(Self.waiting(messages, [Self.review(.running, mark: nil)]).cards.isEmpty)
        // A task that the host does not know counts nothing.
        XCTAssertTrue(Self.waiting(messages, []).cards.isEmpty)
    }

    func testATaskCountsOnceByItsNewestCard() {
        let messages = [
            Self.message(2, [("stopped-old", Self.taskID, "stopped")]),
            Self.message(4, [("review-506", Self.reviewTaskID, "review")]),
            Self.message(9, [("stopped-new", Self.taskID, "stopped")]),
        ]
        let waiting = Self.waiting(messages, [Self.review(), Self.task()])
        XCTAssertEqual(waiting.cards.map(\.cardID), ["review-506", "stopped-new"])
        XCTAssertEqual(waiting.cards.map(\.rowID), [Self.rowID(4), Self.rowID(9)])
    }

    func testThePreparedTranscriptKeepsOnlyTheAgentsMessagesWithCards() {
        let cards = Self.message(3, [("stopped-1", Self.taskID, "stopped")])
        func row(_ sequence: UInt64, _ content: ToasttyTranscriptRow.Content) -> ToasttyTranscriptRow {
            ToasttyTranscriptRow(id: Self.rowID(sequence), timestamp: Date(timeIntervalSince1970: TimeInterval(sequence)), provider: .claude, content: content)
        }
        let prepared = ToasttyPreparedTranscript(rows: [
            row(1, .userMessage(text: cards.text, origin: .local)),
            row(2, .assistantMessage(text: "No cards here.", phase: .final)),
            row(3, .assistantMessage(text: cards.text, phase: .final)),
        ])
        XCTAssertEqual(prepared.cardMessages, [cards])
    }
}
