@testable import ConversationUI
import RemoteProtocol
import SwiftUI
import UIKit
import XCTest
@testable import ToasttyMobileApp

/// The coordinator's answer in the iPhone's chat while its agent writes it
/// (`ToasttyLiveMessage`), in the shared transcript view with the options
/// of the Coordinator tab: the text stands where its row will stand, and a
/// piece of the text draws its own row and not the transcript.
@MainActor
final class ToasttyLiveMessageViewTests: XCTestCase {
    private static let runID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private static let conversationID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!

    private static func row(_ sequence: UInt64, _ content: ToasttyTranscriptRow.Content) -> ToasttyTranscriptRow {
        ToasttyTranscriptRow(
            id: ToasttyTranscriptRowID(
                projectionRunID: runID, projectionGeneration: 1, conversationID: conversationID, sequence: sequence
            ),
            timestamp: Date(timeIntervalSince1970: 1_786_000_000 + TimeInterval(sequence)),
            provider: .claude,
            content: content
        )
    }

    private static func transcript(
        _ rows: [ToasttyTranscriptRow], working: Bool, liveMessage: ToasttyLiveMessage?
    ) -> ToasttyTranscriptView {
        ToasttyTranscriptView(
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
            options: ToasttyConversationScreen.coordinatorTranscriptOptions,
            replyToMessage: { _ in },
            liveMessage: liveMessage
        )
    }

    private func window() throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        return UIWindow(windowScene: scene)
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func descendants<T: UIView>(of view: UIView, as type: T.Type) -> [T] {
        view.subviews.flatMap { subview in
            ((subview as? T).map { [$0] } ?? []) + descendants(of: subview, as: type)
        }
    }

    private func keep(_ view: UIView, name: String) {
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The text grows in the place of the finished message, with the
    /// spinner and the turn's time where the message's buttons will be.
    /// When the row comes, the answer does not move.
    func testTheLiveAnswerStandsWhereItsRowWillStand() throws {
        let answer = [
            "The release is ready.",
            "- The macOS suite passed on the Mac mini.\n- The release notes are drafted.",
            "Say **ship it** and I start the release task.",
        ].joined(separator: "\n\n")
        var earlier: [ToasttyTranscriptRow] = []
        for index in 1 ... 8 {
            earlier.append(Self.row(UInt64(earlier.count + 1), .userMessage(text: "Earlier question \(index)", origin: .local)))
            earlier.append(Self.row(UInt64(earlier.count + 1), .assistantMessage(
                text: "Earlier answer \(index). The coordinator checked the task and reported its state.", phase: .final
            )))
        }
        let question = Self.row(40, .userMessage(text: "Is the release ready?", origin: .local))
        let work = [
            Self.row(41, .assistantMessage(text: "I check the release task.", phase: .commentary)),
            Self.row(42, .toolStarted(callID: "release", name: "Bash", detail: "toastty task get")),
            Self.row(43, .toolFinished(callID: "release", name: "Bash", outcome: .succeeded, detail: nil)),
        ]
        let answerRow = Self.row(50, .assistantMessage(text: answer, phase: .final))

        struct Shown {
            var answerFrame: CGRect
            var spinnerFrames: [CGRect]
            var height: CGFloat
        }
        let window = try window()
        defer { window.isHidden = true; window.rootViewController = nil }
        func show(_ rows: [ToasttyTranscriptRow], live: String?, working: Bool, name: String) throws -> Shown {
            let message = ToasttyLiveMessage()
            if let live { message.show(partialText: live) }
            let host = UIHostingController(rootView: Self.transcript(
                rows, working: working, liveMessage: live == nil ? nil : message
            ))
            window.rootViewController = host
            window.makeKeyAndVisible()
            pump(0.8)
            host.view.layoutIfNeeded()
            keep(host.view, name: name)
            let text = try XCTUnwrap(
                descendants(of: host.view, as: ToasttyTranscriptTextView.self)
                    .first { $0.text.contains("The release is ready") },
                "The answer's text is not drawn in \(name)"
            )
            return Shown(
                answerFrame: text.convert(text.bounds, to: host.view),
                spinnerFrames: descendants(of: host.view, as: ToasttyLayerAnimationUIView.self)
                    .map { $0.convert($0.bounds, to: host.view) },
                height: host.view.bounds.height
            )
        }

        for (name, turn) in [("plain", earlier + [question]), ("after-work", earlier + [question] + work)] {
            // Half of the answer, then all of it, then its row.
            let half = try show(turn, live: String(answer.prefix(70)), working: true, name: "phone-live-answer-\(name)-1-half")
            let whole = try show(turn, live: answer, working: true, name: "phone-live-answer-\(name)-2-whole")
            let row = try show(turn + [answerRow], live: nil, working: false, name: "phone-live-answer-\(name)-3-row")

            XCTAssertEqual(whole.answerFrame.minY, row.answerFrame.minY, accuracy: 0.5, "\(name): the answer moves when its row comes")
            XCTAssertEqual(whole.answerFrame.height, row.answerFrame.height, accuracy: 0.5, "\(name): the answer's size changes")
            XCTAssertEqual(whole.answerFrame.minX, row.answerFrame.minX, accuracy: 0.5)
            XCTAssertEqual(whole.answerFrame.width, row.answerFrame.width, accuracy: 0.5)
            // One spinner, under the text: the turn's own line shows none.
            for live in [half, whole] {
                XCTAssertEqual(live.spinnerFrames.count, 1, "\(name): \(live.spinnerFrames)")
                let spinner = try XCTUnwrap(live.spinnerFrames.first)
                XCTAssertGreaterThanOrEqual(spinner.minY, live.answerFrame.maxY)
                // The working line stands in the room of the buttons: the
                // chat's end is the same with it and with the row.
                XCTAssertLessThan(spinner.maxY, live.height)
            }
            XCTAssertEqual(row.spinnerFrames.count, 0)
        }
    }

    #if DEBUG
    /// What a piece of the agent's answer costs the phone's main thread, in
    /// a chat of 60 turns. Only the live row observes the text, so a piece
    /// draws that row and does not run the transcript's body. The other
    /// way to show the text, as a row of the transcript's state, runs the
    /// body for each piece; the test runs both and keeps the numbers.
    func testAPieceOfTheLiveAnswerDrawsItsRowAndNotTheTranscript() throws {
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
        // Each piece of the first kind adds a line or two on a phone.
        // Claude's pieces at the chat's pace are smaller: a few words.
        let lines = (1 ... 60).map { "Piece \($0) of the story has about a dozen words in it, more or less. " }
        let words = (1 ... 60).map { "and piece \($0) more, " }

        struct Cost {
            var transcriptBodies: Int
            var mainThreadMilliseconds: Double
            /// The cost of each 15 pieces: the text is longer in each.
            var quarters: [Double]
            var lastLineIsOnScreen: Bool
        }
        let window = try window()
        defer { window.isHidden = true; window.rootViewController = nil }
        /// Shows each piece through `showPiece` and gives the cost of all.
        func measure<Content: View>(
            _ content: Content, pieces: [String] = lines, showPiece: (String) -> Void
        ) throws -> Cost {
            let host = UIHostingController(rootView: content)
            window.rootViewController = host
            window.makeKeyAndVisible()
            var text = "The story starts here. "
            showPiece(text)
            pump(1)
            let bodies = ToasttyTranscriptBodyCount.value
            let cpu = Self.threadCPUSeconds()
            var quarters: [Double] = []
            var quarterStart = cpu
            for (index, piece) in pieces.enumerated() {
                text += piece
                showPiece(text)
                // The chat's shortest time between two draws.
                pump(0.1)
                if index % 15 == 14 {
                    let now = Self.threadCPUSeconds()
                    quarters.append((now - quarterStart) * 1_000 / 15)
                    quarterStart = now
                }
            }
            pump(0.5)
            let cost = (Self.threadCPUSeconds() - cpu) * 1_000
            host.view.layoutIfNeeded()
            // A long answer draws as several blocks, one text view each.
            // The lowest view has the answer's end.
            func bottom(_ view: UIView) -> CGFloat { view.convert(view.bounds, to: host.view).maxY }
            let answerViews = descendants(of: host.view, as: ToasttyTranscriptTextView.self)
                // Each piece has "iece" or "more", and no other row has.
                .filter { $0.text.contains("iece") || $0.text.contains("more") }
                .sorted { bottom($0) < bottom($1) }
            let lastWords = String(pieces[59].trimmingCharacters(in: .whitespaces).suffix(12))
            XCTAssertTrue(answerViews.map { $0.text ?? "" }.joined().contains(lastWords), "The last piece is not drawn")
            // The transcript follows its end while the text grows.
            let end = bottom(try XCTUnwrap(answerViews.last, "The answer is not drawn"))
            let height = host.view.bounds.height
            return Cost(
                transcriptBodies: ToasttyTranscriptBodyCount.value - bodies,
                mainThreadMilliseconds: cost,
                quarters: quarters,
                lastLineIsOnScreen: end <= height && end > height - 160
            )
        }

        let state = ToasttyConversationPresentationState(rows: rows, phase: .live, revision: .initial, historyTruncated: false)
        let message = ToasttyLiveMessage()
        let live = try measure(Self.transcript(rows, working: true, liveMessage: message)) {
            message.show(partialText: $0)
        }
        keep(try XCTUnwrap(window.rootViewController?.view), name: "phone-live-answer-long-chat")

        // The same answer in a chat of one turn: the cost of the live row
        // without a long chat around it.
        let shortMessage = ToasttyLiveMessage()
        let shortChat = try measure(Self.transcript(Array(rows.suffix(1)), working: true, liveMessage: shortMessage)) {
            shortMessage.show(partialText: $0)
        }

        let wordsMessage = ToasttyLiveMessage()
        let liveWords = try measure(Self.transcript(rows, working: true, liveMessage: wordsMessage), pieces: words) {
            wordsMessage.show(partialText: $0)
        }

        let holder = TranscriptStateHolder(state: state)
        let asRow = try measure(TranscriptStateHost(holder: holder)) { text in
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
        iPhone Simulator, debug build. 60 pieces of an answer, one draw for each piece, one piece each 100 ms. \
        A piece is a line (the answer grows to 4 KB), or a few words (1.3 KB).
        \(line("live row, lines, chat of 60 turns (\(rows.count) rows)", live))
        \(line("live row, words, chat of 60 turns", liveWords))
        \(line("live row, lines, chat of one turn", shortChat))
        \(line("row of the transcript's state, lines, chat of 60 turns", asRow))
        """
        print("PHONE-LIVE-ANSWER-COST\n\(report)")
        let attachment = XCTAttachment(string: report)
        attachment.name = "phone-live-answer-cost"
        attachment.lifetime = .keepAlways
        add(attachment)

        XCTAssertTrue(live.lastLineIsOnScreen, "The transcript does not follow the growing answer")
        XCTAssertTrue(liveWords.lastLineIsOnScreen, "The transcript does not follow the growing answer")
        // The transcript's body may run for a change of its own state,
        // not for each piece or each line.
        XCTAssertLessThan(live.transcriptBodies, 10, "The transcript's body runs while the answer grows")
        XCTAssertLessThan(liveWords.transcriptBodies, 10, "The transcript's body runs while the answer grows")
        XCTAssertGreaterThanOrEqual(asRow.transcriptBodies, 60)
    }

    private static func threadCPUSeconds() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
    }
    #endif
}

private final class TranscriptStateHolder: ObservableObject {
    @Published var state: ToasttyConversationPresentationState

    init(state: ToasttyConversationPresentationState) {
        self.state = state
    }
}

private struct TranscriptStateHost: View {
    @ObservedObject var holder: TranscriptStateHolder

    var body: some View {
        ToasttyTranscriptView(
            state: holder.state, isSubmitting: false, readAcknowledgementEpoch: .working,
            workingIndicator: ToasttyTranscriptWorkingIndicator(turnElapsed: .init(
                secondsAtReceipt: 5, receivedAtMonotonicTime: ProcessInfo.processInfo.systemUptime
            )),
            jumpToLiveEdgeRequest: .constant(0), canAcknowledgeRead: false,
            options: ToasttyConversationScreen.coordinatorTranscriptOptions
        )
    }
}
