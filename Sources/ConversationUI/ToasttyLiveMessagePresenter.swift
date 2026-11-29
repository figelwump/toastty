import Foundation
import RemoteProtocol

/// Decides when a chat shows the answer that the agent writes
/// (`ToasttyLiveMessage`), and at which pace it draws the text.
///
/// The text is no part of the conversation. The chat draws it after the
/// last row, as it will draw the answer's row, until that row is in the
/// transcript. The text names its row by the row's event ID, so no text is
/// compared. The host calls `update()` in the pass in which its transcript
/// changes, so the text is never there twice and never missing.
///
/// What happens to the text when no finished answer follows:
/// - The agent calls a tool after the text: the text became a message, and
///   its row is a note of the turn's work.
/// - The user stops the turn: the agent's program writes the text so far as
///   a message, and its row is a note of the stopped turn's work.
/// - The process ends, or the turn ends with no message for the text: the
///   host sets no text, and the chat stops showing it.
@MainActor
public final class ToasttyLiveMessagePresenter {
    public typealias Text = RemoteConversationLiveText.Text

    /// How a chat showed one text, for a log.
    public struct Shown: Equatable, Sendable {
        public var id: RemoteConversationLiveText.ID
        /// What ended it. `row` is the transcript row that took the text's
        /// place. `row_did_not_come` is a row that did not come in
        /// `rowWaitTime`.
        public var reason: String
        public var draws: Int
        public var textBytes: Int
        public var duration: Duration
    }

    /// The most time that a text waits for its transcript row after it
    /// went to the conversation. The row comes in the same pass of the
    /// main thread or the next on the Mac, and with the next message of
    /// the stream on a device. A row that does not come, such as one of a
    /// session that the conversation left, must not keep its text in the
    /// chat.
    public static let rowWaitTime: Duration = .seconds(2)

    /// The text as its row draws it.
    public let message = ToasttyLiveMessage()
    /// Whether the transcript draws `message`. It changes when a text
    /// starts and when the transcript's row takes its place, not with the
    /// text.
    public private(set) var showsMessage = false
    /// The newest text that the host has, or `nil` when it has none. The
    /// host calls `update()` after a change.
    public var text: Text?

    private let canShow: @MainActor () -> Bool
    private let hasRow: @MainActor (Set<String>) -> Bool
    private let onShowsMessageChange: @MainActor (Bool) -> Void
    private let onStart: @MainActor (RemoteConversationLiveText.ID) -> Void
    private let onEnd: @MainActor (Shown) -> Void

    /// This text has its row in the transcript, or its row did not come in
    /// time: it shows no more.
    private var replaced: (id: RemoteConversationLiveText.ID, reason: String)?
    /// The text that the chat shows now: since when, in how many draws,
    /// and its size at the last draw.
    private var shown: (id: RemoteConversationLiveText.ID, since: ContinuousClock.Instant, draws: Int, bytes: Int)?
    /// When the chat drew the text last.
    private var drawnAt: ContinuousClock.Instant?
    /// Draws the newest text once the time between two draws is over.
    private var draw: Task<Void, Never>?
    /// Stops showing a text whose transcript row does not come.
    private var rowWait: (id: RemoteConversationLiveText.ID, task: Task<Void, Never>)?

    /// - Parameters:
    ///   - canShow: the chat shows the conversation that the text is for.
    ///   - hasRow: the chat's transcript has a row with one of these event
    ///     IDs.
    ///   - onShowsMessageChange: `showsMessage` changed.
    ///   - onStart: the chat started to show a text.
    ///   - onEnd: the chat stopped showing a text.
    public init(
        canShow: @escaping @MainActor () -> Bool,
        hasRow: @escaping @MainActor (Set<String>) -> Bool,
        onShowsMessageChange: @escaping @MainActor (Bool) -> Void,
        onStart: @escaping @MainActor (RemoteConversationLiveText.ID) -> Void = { _ in },
        onEnd: @escaping @MainActor (Shown) -> Void = { _ in }
    ) {
        self.canShow = canShow
        self.hasRow = hasRow
        self.onShowsMessageChange = onShowsMessageChange
        self.onStart = onStart
        self.onEnd = onEnd
    }

    deinit {
        draw?.cancel()
        rowWait?.task.cancel()
    }

    /// Shows, changes or hides the text. The first text and the end of the
    /// text apply at once. More of the same text waits for
    /// `RemoteConversationLiveText.updateInterval`, so a fast stream draws
    /// the chat's last row a few times each second and not once for each
    /// piece.
    public func update() {
        let text: Text
        switch textToShow() {
        case .show(let shownText):
            text = shownText
        case .none(let reason):
            draw?.cancel()
            draw = nil
            setShowsMessage(false)
            message.show(partialText: "")
            noteEnd(reason: reason)
            return
        }
        let now = ContinuousClock.now
        if showsMessage, shown?.id == text.id, let drawnAt {
            let due = drawnAt + RemoteConversationLiveText.updateInterval(textBytes: text.text.utf8.count)
            if now < due {
                guard draw == nil else { return }
                draw = Task { @MainActor [weak self] in
                    try? await Task.sleep(until: due, clock: .continuous)
                    guard Task.isCancelled == false, let self else { return }
                    self.draw = nil
                    self.update()
                }
                return
            }
        }
        draw?.cancel()
        draw = nil
        message.show(partialText: text.text)
        drawnAt = now
        // Text that is only white space, or only the start of an offers
        // block, draws nothing yet.
        let shows = message.text.isEmpty == false
        setShowsMessage(shows)
        guard shows else { return }
        if shown?.id != text.id {
            noteEnd(reason: "next_text")
            shown = (text.id, now, 0, 0)
            onStart(text.id)
        }
        shown?.draws += 1
        shown?.bytes = text.text.utf8.count
    }

    /// The text to show now, or why none shows. It shows while the chat
    /// shows the text's conversation, and until the text's row is in the
    /// transcript.
    private enum TextToShow {
        case show(Text)
        case none(reason: String)
    }

    private func textToShow() -> TextToShow {
        guard let text else { return .none(reason: "no_text") }
        if text.id == replaced?.id {
            return .none(reason: replaced?.reason ?? "row")
        }
        if text.isInConversation {
            if hasRow(Set(text.rowEventIDs)) {
                replaced = (text.id, "row")
                return .none(reason: "row")
            }
            // The wait runs from the moment the host has the rows' IDs,
            // also while the chat does not show: a chat that shows later
            // must not start with a text whose time is over.
            waitForRow(of: text.id)
        }
        guard canShow() else { return .none(reason: "chat_not_shown") }
        return .show(text)
    }

    private func waitForRow(of id: RemoteConversationLiveText.ID) {
        guard rowWait?.id != id else { return }
        rowWait?.task.cancel()
        rowWait = (id, Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.rowWaitTime)
            guard Task.isCancelled == false, let self, self.rowWait?.id == id else { return }
            self.rowWait = nil
            guard self.text?.id == id, self.replaced?.id != id else { return }
            self.replaced = (id, "row_did_not_come")
            self.update()
        })
    }

    private func setShowsMessage(_ shows: Bool) {
        guard shows != showsMessage else { return }
        showsMessage = shows
        onShowsMessageChange(shows)
    }

    private func noteEnd(reason: String) {
        guard let shown else { return }
        self.shown = nil
        onEnd(Shown(
            id: shown.id,
            reason: reason,
            draws: shown.draws,
            textBytes: shown.bytes,
            duration: ContinuousClock.now - shown.since
        ))
    }
}
