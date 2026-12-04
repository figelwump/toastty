import Foundation
import RemoteProtocol

// MARK: - Cards that wait for the user

/// The tasks of `TOASTTY_MOBILE_FIXTURE_WAITING_CARDS=<n>` and the
/// coordinator's messages with their cards, oldest first: the cards of the
/// design's mockup, so that screenshots compare with it.
public extension ToasttyMobileFixture {
    static let waitingCardCount = 8

    /// `home` with the first `count` waiting tasks on its board, all in Needs you.
    static func withWaitingCards(_ count: Int, in home: MobileHomeSnapshot) -> MobileHomeSnapshot {
        guard var board = home.taskBoard?.source else { return home }
        let tasks = waitingCards.prefix(count).map(\.task)
        board.tasks += tasks
        board.needsYou += tasks.map { RemoteTaskBoardEntry(taskID: $0.id) }
        return MobileHomeSnapshot(hostName: home.hostName, workspaces: home.workspaces, taskBoard: MobileTaskBoard(board))
    }

    /// The coordinator's message with the card of the waiting task `index`.
    static func waitingCardMessage(_ index: Int) -> String {
        let card = waitingCards[index]
        return """
            [\(card.task.title)](toastty://task/\(card.task.id.uuidString)) \(card.lead)

            ```toastty-cards
            {"cards": [{"id": "\(card.id)", "task": "\(card.task.id.uuidString)", "kind": "\(card.kind)",
              "text": "\(card.text.joined(separator: "\\n"))"\(card.fields)}]}
            ```
            """
    }

    private struct WaitingCard {
        var id: String
        var kind: String
        var lead: String
        var text: [String]
        /// More JSON fields of the card.
        var fields = ""
        var task: RemoteTaskSummary
    }

    private static let waitingCards: [WaitingCard] = {
        func taskID(_ number: Int) -> UUID {
            UUID(uuidString: String(format: "D5000000-0000-0000-0000-%012d", number))!
        }
        func task(
            _ number: Int, _ title: String, attention: RemoteTaskAttention, status: String, pullRequest: Int? = nil,
            control: RemoteTaskMergeControl? = nil, actions: [RemoteTaskActionItem] = [], question: RemoteTaskQuestion? = nil,
            scratchpads: [RemoteTaskScratchpad] = []
        ) -> RemoteTaskSummary {
            RemoteTaskSummary(
                id: taskID(number), title: title, group: .needsYou, statusLine: status,
                stageTitle: "Needs you", stageReason: status,
                projectWorkspaceID: previewWorkspaceID, projectTitle: "toastty",
                pullRequest: pullRequest.map {
                    RemoteTaskPullRequest(
                        number: $0, url: URL(string: "https://github.com/example/toastty/pull/\($0)")!, state: .open, checks: .passing
                    )
                },
                activityAt: Date(), mergeControl: control, actions: actions, attention: attention, question: question,
                scratchpads: scratchpads
            )
        }
        func review(
            _ number: Int, _ title: String, _ id: String, pullRequest: Int, lead: String = "is ready for your review.", _ text: [String]
        ) -> WaitingCard {
            WaitingCard(id: id, kind: "review", lead: lead, text: text, task: task(
                number, title, attention: .review, status: "Ready for your review", pullRequest: pullRequest,
                control: mergeControl(pullRequest: pullRequest), actions: [mergeItem, archiveItem],
                scratchpads: [RemoteTaskScratchpad(documentID: taskID(number), title: "Verification report")]
            ))
        }
        func question(
            _ number: Int, _ title: String, _ id: String, lead: String, _ question: String, _ text: [String], choices: String
        ) -> WaitingCard {
            let request = UUID(uuidString: String(format: "D6000000-0000-0000-0000-%012d", number))!
            return WaitingCard(
                id: id, kind: "question", lead: lead, text: text,
                fields: ", \"request\": \"\(request.uuidString)\", \(choices)",
                task: task(
                    number, title, attention: .awaitingReply, status: "Asks: \(question)", actions: [archiveItem],
                    question: RemoteTaskQuestion(id: request, text: question)
                )
            )
        }
        return [
            review(1, "Toastty saved-state lock", "lock", pullRequest: 611, [
                "- **Cause:** two copies of Toastty could open the same saved state and overwrite each other.",
                "- **Fix:** the second copy quits at once, and an alert names the running copy.",
                "- **Changes:** the launch path and one alert.",
                "- **For you:** merge.",
            ]),
            question(
                2, "iPhone alerts for repeated failures", "alerts", lead: "asks what a second failure does.",
                "Should a second failure send a second alert?", [
                    "- **Proof:** a mockup of each answer is in its Scratchpad.",
                    "- **For you:** pick A: a slower failure already does this.",
                ],
                choices: "\"choices\": [\"A: Send a second alert\", \"B: Replace the old alert\", \"C: Stay silent\"], "
                    + "\"suggested\": \"A: Send a second alert\""
            ),
            WaitingCard(
                id: "setup", kind: "stopped", lead: "did not start.", text: [
                    "- **Cause:** the package download timed out while Toastty made the worktree.",
                    "- **For you:** retry; the download works again.",
                ],
                task: task(
                    3, "Website screenshots for 0.6", attention: .setupFailed, status: "⚠ setup failed",
                    actions: [RemoteTaskActionItem(action: .retry, title: "Retry Setup"), deleteItem]
                )
            ),
            review(4, "Sender messages as one quiet line", "quiet", pullRequest: 629, [
                "- **Changes:** a message from a task shows as one line that opens in place.",
                "- **For you:** merge if the centered line looks right to you.",
            ]),
            review(5, "Background jobs, part 2", "jobs", pullRequest: 471, [
                "- **Changes:** a job works on a copy, and nothing is live until you publish.",
                "- **For you:** merge PR #468 first, then this one.",
            ]),
            WaitingCard(
                id: "google", kind: "review", lead: "has its answer.", text: [
                    "- **Cause:** the sign-in came back without its cookie, so the server refused it.",
                    "- **For you:** complete the task, or reply “log it” for a log line.",
                ],
                task: task(
                    6, "Cause of the sign-in retry", attention: .readyForReview, status: "Ready for your review",
                    control: RemoteTaskMergeControl(
                        kind: .completeTask, title: "Complete Task",
                        action: RemoteTaskActionItem(action: .markDone, title: "Complete Task")
                    ),
                    actions: [markDoneItem, archiveItem]
                )
            ),
            question(
                7, "Live check of the saved-state lock", "live", lead: "asks for a second run.",
                "Restart the live check on the Mac mini?",
                ["- **For you:** pick Yes; the check now stops after 15 minutes at most."],
                choices: "\"choices\": [\"Yes\", \"No\"], \"suggested\": \"Yes\""
            ),
            review(8, "Focus mode keeps the right panel", "fresh", pullRequest: 661, [
                "- **Cause:** focus mode gave the right panel no width.",
                "- **Fix:** the right panel stays open when focus mode starts.",
                "- **For you:** merge.",
            ]),
        ]
    }()
}
