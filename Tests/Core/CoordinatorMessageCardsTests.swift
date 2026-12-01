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
/// the checks that a newer Mac sends breaking the whole pull request.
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
        // The array alone is a block too.
        #expect(CoordinatorMessageCardGroup(json: "[\(Self.card())]")?.cards.map(\.id) == ["review-506"])
    }

    /// A later kind adds its own fields, and this build draws it as a card
    /// of a kind it does not know.
    @Test func anUnknownKindAndUnknownFieldsStayACard() throws {
        let json = "[" + Self.card(kind: "question", extra: #", "choices": [{"key": "A"}], "suggested": "A""#) + "]"
        let card = try #require(CoordinatorMessageCardGroup(json: json)?.cards.first)
        #expect(card.kindName == "question")
        #expect(card.kind == nil)
    }

    @Test func aBrokenBlockIsNoGroup() {
        let tooMany = (0...CoordinatorMessageCardGroup.maximumCardCount).map { Self.card(id: "card-\($0)") }
        for json in [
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
        ] {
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
}
