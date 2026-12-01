import Combine
import ConversationUI
import Foundation
import RemoteProtocol
import XCTest

/// The rules that the Mac's and the phone's coordinator chats share for the
/// answer that the agent writes (`ToasttyLiveMessagePresenter`): when the
/// text shows, at which pace it is drawn, and how its transcript row takes
/// its place. Both test targets compile this file.
///
/// Failure modes covered: a draw for each piece of a fast stream; the last
/// pieces never drawn; the text and its row both there, or neither, at the
/// switch; a text that comes back after its row took its place; a text
/// whose row never comes staying for good; a text of a chat that is not
/// shown; text that is only white space shown as an empty row; a new
/// process whose first text has the number of an old one.
@MainActor
final class ToasttyLiveMessagePresenterTests: XCTestCase {
    /// A chat with rows, as the presenter sees it.
    @MainActor
    private final class Chat {
        var isShown = true
        var rowEventIDs: Set<String> = []
        var showsChanges: [Bool] = []
        var started: [RemoteConversationLiveText.ID] = []
        var ended: [ToasttyLiveMessagePresenter.Shown] = []
        private(set) lazy var presenter = ToasttyLiveMessagePresenter(
            canShow: { [unowned self] in self.isShown },
            hasRow: { [unowned self] eventIDs in self.rowEventIDs.isDisjoint(with: eventIDs) == false },
            onShowsMessageChange: { [unowned self] in self.showsChanges.append($0) },
            onStart: { [unowned self] in self.started.append($0) },
            onEnd: { [unowned self] in self.ended.append($0) }
        )

        func set(_ text: ToasttyLiveMessagePresenter.Text?) {
            presenter.text = text
            presenter.update()
        }

        /// How many times the chat shows the answer: as the live text, as
        /// its row, or both.
        func copies(of text: ToasttyLiveMessagePresenter.Text) -> Int {
            (presenter.showsMessage ? 1 : 0) + (rowEventIDs.isDisjoint(with: text.rowEventIDs) ? 0 : 1)
        }
    }

    private static let id = RemoteConversationLiveText.ID(session: "process-1", serial: 1)

    private static func text(
        _ text: String, id: RemoteConversationLiveText.ID = id, rows: [String] = []
    ) -> ToasttyLiveMessagePresenter.Text {
        .init(id: id, text: text, rowEventIDs: rows)
    }

    func testTheTextShowsAtOnceAndItsRowTakesItsPlaceInOnePass() {
        let chat = Chat()
        XCTAssertFalse(chat.presenter.showsMessage)

        chat.set(Self.text("The sky"))
        XCTAssertTrue(chat.presenter.showsMessage)
        XCTAssertEqual(chat.presenter.message.text, "The sky")
        XCTAssertEqual(chat.started, [Self.id])

        // The text went to the conversation. Its row is not there yet:
        // the text stays, once.
        let finished = Self.text("The sky is blue.", rows: ["claude:answer-1"])
        chat.set(finished)
        XCTAssertEqual(chat.copies(of: finished), 1)
        XCTAssertTrue(chat.presenter.showsMessage)

        // The row comes. The host updates in the same pass: the row is
        // there, and the text is not.
        chat.rowEventIDs.insert("claude:answer-1")
        chat.presenter.update()
        XCTAssertEqual(chat.copies(of: finished), 1)
        XCTAssertFalse(chat.presenter.showsMessage)
        XCTAssertEqual(chat.presenter.message.text, "")
        XCTAssertEqual(chat.ended.map(\.reason), ["row"])
        XCTAssertEqual(chat.showsChanges, [true, false])

        // The same text once more, as a frame that comes late or a
        // transcript that loads again without the row: it does not come
        // back.
        chat.rowEventIDs.removeAll()
        chat.set(Self.text("The sky is"))
        chat.set(finished)
        XCTAssertFalse(chat.presenter.showsMessage)

        // The next text of the turn is a new one.
        let next = RemoteConversationLiveText.ID(session: "process-1", serial: 2)
        chat.set(Self.text("Two files.", id: next))
        XCTAssertTrue(chat.presenter.showsMessage)
        XCTAssertEqual(chat.presenter.message.text, "Two files.")
        // A new process counts from 1 again under another session.
        let resumed = RemoteConversationLiveText.ID(session: "process-2", serial: 1)
        chat.set(Self.text("After the restart", id: resumed))
        XCTAssertEqual(chat.presenter.message.text, "After the restart")
        XCTAssertEqual(chat.started, [Self.id, next, resumed])
        XCTAssertEqual(chat.ended.map(\.reason), ["row", "next_text"])
    }

    func testAFastStreamDrawsAFewTimesEachSecondAndDrawsTheLastPiece() async throws {
        let chat = Chat()
        var draws = 0
        let observer = chat.presenter.message.$text.dropFirst().sink { _ in draws += 1 }
        defer { observer.cancel() }

        let started = ContinuousClock.now
        var text = ""
        // 600 pieces in bursts of 20, as Claude Code writes them.
        for piece in 0 ..< 600 {
            text += "word\(piece) "
            chat.set(Self.text(text))
            if piece % 20 == 19 { try await Task.sleep(for: .milliseconds(20)) }
        }
        let elapsed = ContinuousClock.now - started
        let interval = RemoteConversationLiveText.updateInterval(textBytes: 0)
        XCTAssertLessThanOrEqual(draws, Int(elapsed / interval) + 2, "\(draws) draws in \(elapsed)")
        XCTAssertGreaterThanOrEqual(draws, 2)
        // The last pieces are drawn after the interval, with no new piece.
        try await Task.sleep(for: RemoteConversationLiveText.updateInterval(textBytes: text.utf8.count) + .milliseconds(300))
        XCTAssertEqual(chat.presenter.message.text, text.trimmingCharacters(in: .whitespaces))
        XCTAssertEqual(chat.showsChanges, [true])

        // A long text draws less often.
        XCTAssertGreaterThan(
            RemoteConversationLiveText.updateInterval(textBytes: 20_000),
            RemoteConversationLiveText.updateInterval(textBytes: 1_000)
        )
    }

    func testTheTextGoesWithItsSourceAndWithTheChat() {
        let chat = Chat()
        chat.set(Self.text("Half a sen"))
        XCTAssertTrue(chat.presenter.showsMessage)

        // The chat is not shown: nothing is drawn. It shows the text of
        // then when it comes back.
        chat.isShown = false
        chat.presenter.update()
        XCTAssertFalse(chat.presenter.showsMessage)
        XCTAssertEqual(chat.presenter.message.text, "")
        chat.set(Self.text("Half a sentence and more"))
        XCTAssertFalse(chat.presenter.showsMessage)
        chat.isShown = true
        chat.presenter.update()
        XCTAssertEqual(chat.presenter.message.text, "Half a sentence and more")

        // Stop, the end of the process, or the end of the connection:
        // the host has no text, and it goes at once.
        chat.set(nil)
        XCTAssertFalse(chat.presenter.showsMessage)
        XCTAssertEqual(chat.presenter.message.text, "")
        XCTAssertEqual(chat.ended.map(\.reason), ["chat_not_shown", "no_text"])

        // Text that is only white space, or only the start of an offers
        // block, draws no row yet.
        chat.set(Self.text(" \n", id: .init(session: "process-1", serial: 2)))
        XCTAssertFalse(chat.presenter.showsMessage)
        chat.set(Self.text(" \nNow words", id: .init(session: "process-1", serial: 2)))
        XCTAssertTrue(chat.presenter.showsMessage)
    }

    func testATextWhoseRowDoesNotComeStopsShowing() async throws {
        let chat = Chat()
        // The text went to the conversation, and no row comes: the
        // conversation left that session.
        let lost = Self.text("Lost answer", rows: ["claude:no-such-row"])
        chat.set(lost)
        XCTAssertTrue(chat.presenter.showsMessage)
        try await Task.sleep(for: ToasttyLiveMessagePresenter.rowWaitTime + .milliseconds(400))
        XCTAssertFalse(chat.presenter.showsMessage)
        XCTAssertEqual(chat.ended.map(\.reason), ["row_did_not_come"])
        // More of the same text does not bring it back.
        chat.set(lost)
        XCTAssertFalse(chat.presenter.showsMessage)

        // The wait runs while the chat does not show. A chat that shows
        // after it does not start with a text whose time is over.
        let hidden = Chat()
        hidden.isShown = false
        let late = Self.text("Late answer", id: .init(session: "process-1", serial: 2), rows: ["claude:late-row"])
        hidden.set(late)
        try await Task.sleep(for: ToasttyLiveMessagePresenter.rowWaitTime + .milliseconds(400))
        hidden.isShown = true
        hidden.presenter.update()
        XCTAssertFalse(hidden.presenter.showsMessage)
        // Within its time, a text shows as soon as the chat does.
        let soon = Self.text("Soon", id: .init(session: "process-1", serial: 3), rows: ["claude:soon-row"])
        hidden.isShown = false
        hidden.set(soon)
        hidden.isShown = true
        hidden.presenter.update()
        XCTAssertTrue(hidden.presenter.showsMessage)
    }
}
