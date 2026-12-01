import CoreState
import Foundation
import Testing

struct TaskFinishedWorkTests {
    @Test func reasonNamesTheStrongestFinish() {
        let now = Date()
        #expect(TaskFinishedWork.reason(mergedAt: nil, doneAt: nil, archivedAt: nil, isRelease: false) == nil)
        #expect(TaskFinishedWork.reason(mergedAt: nil, doneAt: now, archivedAt: nil, isRelease: false) == .done)
        #expect(TaskFinishedWork.reason(mergedAt: now, doneAt: now, archivedAt: nil, isRelease: false) == .merged)
        #expect(TaskFinishedWork.reason(mergedAt: now, doneAt: now, archivedAt: now, isRelease: false) == .archived)
        // A release's preparation pull request merges in the middle of the
        // release, which keeps its own rules for that link.
        #expect(TaskFinishedWork.reason(mergedAt: now, doneAt: now, archivedAt: nil, isRelease: true) == nil)
    }

    @Test func onlyPullRequestCreateOpensAPullRequest() {
        #expect(TaskFinishedWork.opensPullRequest(ghArguments: ["pr", "create", "--fill"]))
        #expect(TaskFinishedWork.opensPullRequest(ghArguments: ["pr", "new"]))
        #expect(TaskFinishedWork.opensPullRequest(ghArguments: ["pr", "view", "33"]) == false)
        #expect(TaskFinishedWork.opensPullRequest(ghArguments: ["pr"]) == false)
        #expect(TaskFinishedWork.opensPullRequest(ghArguments: ["issue", "create"]) == false)
        #expect(TaskFinishedWork.opensPullRequest(ghArguments: []) == false)
    }

    @Test func createRefusalReadsTheTaskGetResponse() throws {
        func response(_ fields: String, ok: Bool = true) -> Data {
            Data(#"{"kind":"response","ok":\#(ok),"result":{\#(fields)}}"#.utf8)
        }
        let url = "https://github.com/example/gusset/pull/31"
        let open = #""doneAt":null,"mergedAt":null,"archivedAt":null,"pullRequestURL":"\#(url)""#
        #expect(TaskFinishedWork.createRefusal(taskGetResponse: response(open)) == nil)

        let merged = #""doneAt":"2026-12-01T01:09:00Z","mergedAt":"2026-12-01T01:09:00Z","archivedAt":null,"pullRequestURL":"\#(url)""#
        let refusal = try #require(TaskFinishedWork.createRefusal(taskGetResponse: response(merged)))
        #expect(refusal == TaskFinishedWork.createRefusal(.merged, pullRequestURL: url))
        #expect(refusal.contains(url))
        #expect(refusal.contains(TaskFinishedWork.newTaskCommand))

        let done = #""doneAt":"2026-12-01T01:09:00Z","mergedAt":null,"archivedAt":null,"pullRequestURL":null"#
        #expect(TaskFinishedWork.createRefusal(taskGetResponse: response(done)) == TaskFinishedWork.createRefusal(.done, pullRequestURL: nil))

        let release = #""doneAt":null,"mergedAt":"2026-12-01T01:09:00Z","archivedAt":null,"release":{"childTaskIDs":[]}"#
        #expect(TaskFinishedWork.createRefusal(taskGetResponse: response(release)) == nil)
        #expect(TaskFinishedWork.createRefusal(taskGetResponse: response(merged, ok: false)) == nil)
        #expect(TaskFinishedWork.createRefusal(taskGetResponse: Data("not json".utf8)) == nil)
    }
}
