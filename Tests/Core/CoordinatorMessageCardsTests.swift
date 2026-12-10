import Foundation
import RemoteProtocol
import Testing

/// The coordinator's cards as it writes them in a `toastty-cards` block, and
/// the checks of a task's pull request on the wire.
///
/// Failure modes covered: a block that is not JSON, has no card or too
/// many; a card without an ID, a task or a kind; an ID that another card of
/// the block has or that has a space; a task that is a link or a title, not
/// a task ID; a kind with a space; an unknown kind taken as a broken block;
/// unknown fields that a later kind adds taken as a broken block; a value of
/// the checks that a newer Mac sends breaking the whole pull request; a
/// task's reason or release lost on the wire, or one that a newer or broken
/// Mac sends breaking the whole task.
struct CoordinatorMessageCardsTests {
    private static let taskID = UUID(uuidString: "DB714709-3A70-4557-9319-0A10D54A7FC6")!
    private static let otherTaskID = UUID(uuidString: "951EB8B6-0373-4172-9C68-A4EC9A12D50E")!

    private static func card(
        id: String = "review-506",
        task: String = taskID.uuidString,
        kind: String = "review",
        extra: String = ""
    ) -> String {
        #"{"id": "\#(id)", "task": "\#(task)", "kind": "\#(kind)", "text": "  What it changes.\n\nWhat is not covered.  "\#(extra)}"#
    }

    @Test func aBlockGivesItsCardsInOrder() throws {
        let json = #"{"cards": [\#(Self.card()), {"id": "review-507", "task": "\#(Self.otherTaskID.uuidString.lowercased())", "kind": "Review"}]}"#
        let group = try #require(CoordinatorMessageCardGroup(json: json))
        #expect(group.cards == [
            CoordinatorMessageCard(id: "review-506", taskID: Self.taskID, kindName: "review", text: "What it changes.\n\nWhat is not covered."),
            CoordinatorMessageCard(id: "review-507", taskID: Self.otherTaskID, kindName: "review", text: ""),
        ])
        #expect(group.cards.map(\.kind) == [.review, .review])
        let kinds = #"[\#(Self.card(id: "a", kind: "stopped")), \#(Self.card(id: "b", kind: "Released")), \#(Self.card(id: "c", kind: "note"))]"#
        #expect(CoordinatorMessageCardGroup(json: kinds)?.cards.map(\.kind) == [.stopped, .released, .note])
        // The array alone is a block too.
        #expect(CoordinatorMessageCardGroup(json: "[\(Self.card())]")?.cards.map(\.id) == ["review-506"])
    }

    /// A later kind adds its own fields, and this build draws it as a card
    /// of a kind it does not know.
    @Test func anUnknownKindAndUnknownFieldsStayACard() throws {
        let json = "[" + Self.card(kind: "poll", extra: #", "choices": [{"key": "A"}], "suggested": "A""#) + "]"
        let card = try #require(CoordinatorMessageCardGroup(json: json)?.cards.first)
        #expect(card.kindName == "poll")
        #expect(card.kind == nil)
    }

    @Test func aBrokenBlockIsNoGroup() {
        let tooMany = (0...CoordinatorMessageCardGroup.maximumCardCount).map { Self.card(id: "card-\($0)") }
        let invalidBlocks: [String] = [
            "not json",
            #"{"cards": "#,
            #"{"cards": []}"#,
            "[]",
            "[" + tooMany.joined(separator: ",") + "]",
            #"[{"task": "\#(Self.taskID.uuidString)", "kind": "review"}]"#,
            #"[{"id": "a", "kind": "review"}]"#,
            #"[{"id": "a", "task": "\#(Self.taskID.uuidString)"}]"#,
            "[" + Self.card(id: "two words") + "]",
            "[" + Self.card(id: "") + "]",
            "[" + Self.card() + "," + Self.card() + "]",
            "[" + Self.card(task: "[Fix it](toastty://task/\(Self.taskID.uuidString))") + "]",
            "[" + Self.card(task: "Fix the unread dot") + "]",
            "[" + Self.card(kind: "") + "]",
            "[" + Self.card(kind: "review now") + "]",
        ]
        for json in invalidBlocks {
            #expect(CoordinatorMessageCardGroup(json: json) == nil, "\(json)")
        }
    }

    // MARK: - Checks on the wire

    @Test func theChecksOfAPullRequestGoOnTheWire() throws {
        let url = try #require(URL(string: "https://github.com/example/toastty/pull/506"))
        let pullRequest = RemoteTaskPullRequest(number: 506, url: url, state: .open, checks: .passing)
        let data = try JSONEncoder().encode(pullRequest)
        #expect(try JSONDecoder().decode(RemoteTaskPullRequest.self, from: data) == pullRequest)

        // An older Mac sends no checks; a pull request without checks
        // writes none.
        let older = #"{"number": 506, "url": "https://github.com/example/toastty/pull/506", "state": "open"}"#
        let decoded = try JSONDecoder().decode(RemoteTaskPullRequest.self, from: Data(older.utf8))
        #expect(decoded == RemoteTaskPullRequest(number: 506, url: url, state: .open))
        let written = try #require(String(data: try JSONEncoder().encode(decoded), encoding: .utf8))
        #expect(written.contains("checks") == false)

        // A value that a newer Mac sends reads as no checks, and the pull
        // request stays.
        let newer = #"{"number": 506, "url": "https://github.com/example/toastty/pull/506", "checks": "skipped"}"#
        #expect(try JSONDecoder().decode(RemoteTaskPullRequest.self, from: Data(newer.utf8))
            == RemoteTaskPullRequest(number: 506, url: url))
    }

    // MARK: - Why a task needs the user, and a release, on the wire

    private static func summary(attention: RemoteTaskAttention? = nil, release: RemoteTaskRelease? = nil) -> RemoteTaskSummary {
        RemoteTaskSummary(
            id: taskID, title: "Fix the dot", group: .needsYou, statusLine: "⚠ setup failed",
            stageTitle: "Needs you", stageReason: "create_hook exited 1",
            activityAt: Date(timeIntervalSince1970: 0), attention: attention, release: release
        )
    }

    @Test func aTasksReasonAndReleaseGoOnTheWire() throws {
        let task = Self.summary(attention: .startWaitsInTerminal, release: RemoteTaskRelease(tags: ["v0.10.1", "ios-v0.1.0"]))
        let data = try JSONEncoder().encode(task)
        let written = try #require(String(data: data, encoding: .utf8))
        #expect(written.contains(#""attention":"start_waits_in_terminal""#))
        #expect(try JSONDecoder().decode(RemoteTaskSummary.self, from: data) == task)

        // A task without them writes neither, as an older Mac's task.
        let plain = try #require(String(data: try JSONEncoder().encode(Self.summary()), encoding: .utf8))
        #expect(plain.contains("attention") == false)
        #expect(plain.contains("release") == false)
        #expect(try JSONDecoder().decode(RemoteTaskSummary.self, from: Data(plain.utf8)) == Self.summary())

        // A reason that a newer Mac sends reads as none, and a release that
        // cannot be read reads as none, and the task stays.
        for (field, value) in [("attention", #""waits_for_a_reboot""#), ("release", #""v1""#), ("release", #"{"tags": 3}"#)] {
            let newer = plain.dropLast() + #","\#(field)":\#(value)}"#
            #expect(try JSONDecoder().decode(RemoteTaskSummary.self, from: Data(newer.utf8)) == Self.summary(), "\(newer)")
        }

        // A finished release task carries its tags too.
        let finished = RemoteFinishedTask(
            id: Self.taskID, title: "Release toastty", group: .done, stageTitle: "Done", stageReason: "marked done",
            statusLine: "Done", release: RemoteTaskRelease(tags: ["v0.10.1"])
        )
        #expect(try JSONDecoder().decode(RemoteFinishedTask.self, from: try JSONEncoder().encode(finished)) == finished)
    }

    /// The stopped card opens for the stops and the terminal's button for
    /// the stops that wait there; a question, a review and an unread turn
    /// are not stops.
    @Test func theStopsAreTheReasonsThatOnlyTheUserMovesOn() {
        let stops: [RemoteTaskAttention] = [
            .pickWorkspace, .setupFailed, .moveFailed, .taskSpaceClosed, .agentNeedsInput, .startWaitsInTerminal, .agentError,
            .cleanupStopped,
        ]
        for attention in stops {
            #expect(attention.isStop, "\(attention)")
        }
        for attention in [RemoteTaskAttention.awaitingReply, .review, .readyForReview, .agentFinished] {
            #expect(attention.isStop == false, "\(attention)")
            #expect(attention.waitsInTerminal == false, "\(attention)")
        }
        #expect(stops.filter(\.waitsInTerminal) == [.agentNeedsInput, .startWaitsInTerminal, .agentError])
    }
}
